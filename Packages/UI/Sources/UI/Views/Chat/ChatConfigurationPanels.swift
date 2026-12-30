import DWorkbench
import Foundation
import SwiftUI

/// Keep the caption with its setting and let long labels grow vertically.
struct ChatSettingSwitch: View {
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.cornerInset) {
                Text(title)
                if let detail { Text(detail).workbenchSettingNote() }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
            Toggle(title, isOn: $isOn)
                .labelsHidden().toggleStyle(.switch)
                .accessibilityLabel(title).accessibilityHint(detail ?? "")
        }
        .frame(minHeight: WorkbenchDesign.Height.row)
    }
}

struct ChatSettingRow<Control: View>: View {
    let title: String
    var numeric = false
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            Text(title).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            control()
                .multilineTextAlignment(numeric ? .trailing : .leading)
                .frame(maxWidth: numeric ? WorkbenchDesign.Control.textFieldMaxWidth : .infinity, alignment: .trailing)
        }
        .frame(minHeight: WorkbenchDesign.Height.row)
    }
}

struct ChatSettingField: View {
    let title: String
    @Binding var text: String
    var numeric = false
    var identifier: String? = nil

    var body: some View {
        ChatSettingRow(title: title, numeric: numeric) {
            let field = TextField("", text: $text)
                .textFieldStyle(WorkbenchGlassTextFieldStyle())
                .accessibilityLabel(title)
            if let identifier { field.accessibilityIdentifier(identifier) }
            else { field }
        }
    }
}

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
        !attempt.answerBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        session.messages.contains(where: { $0.id == attempt.assistantMessageID && $0.attemptID == attempt.id })
    }

    static func choose(_ attempt: ChatAttempt, sessionID: UUID, chat: ChatController) throws {
        guard let session = chat.state.sessions.first(where: { $0.id == sessionID }),
              canChoose(session, attempt: attempt, chat: chat) else {
            throw DIssue(code: "chat.error.configurationBusy")
        }
        try chat.selectLeaf(attempt.assistantMessageID, sessionID: sessionID)
    }

    static func compareCurrent(_ source: ChatAttempt, sessionID: UUID,
                               chat: ChatController) async throws {
        guard let session = chat.state.sessions.first(where: { $0.id == sessionID }),
              canCompare(session, source: source, chat: chat),
              let configuration = session.configuration else {
            throw DIssue(code: "chat.error.compareUnavailable")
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
                throw DIssue(code: "chat.error.saveConfiguration")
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
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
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

    private func text(_ key: String, _ english: String = "", _ chinese: String = "") -> String {
        workflowText(language, "chat.config." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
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
        guard isAvailable() else { issue = workflowText(language, "chat.organization.defaults.targetChanged"); issueCode = "chat.organization.defaults.targetChanged"; return }
        guard validName, !invalidCapture else { return }
        guard editingID == nil || original != nil else {
            issue = text("removed"); issueCode = "chat.config.removed"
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
        guard isAvailable() else { throw DIssue(workflowText(language, "chat.organization.defaults.targetChanged"), code: "chat.organization.defaults.targetChanged") }
        saving = true; defer { saving = false }
        if !closeSaveApplied {
            save()
            guard issue == nil, !draftLoaded else {
                throw DIssue(issue ?? text("closeSaveInvalid"), code: issueCode ?? "chat.config.closeSaveInvalid", arguments: issueArguments)
            }
            closeSaveApplied = true; editorOpen = true; draftLoaded = true
        }
        do {
            try await chat.flush()
            guard isAvailable() else { throw DIssue(workflowText(language, "chat.organization.defaults.targetChanged"), code: "chat.organization.defaults.targetChanged") }
            issue = nil
            closeSaveApplied = false; editorOpen = false; draftLoaded = false
        } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:]; throw error }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeading { Text(CommonText.chatPresets.text(language)).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold) }
            HStack {
                Text(text("future"))
                    .workbenchSettingNote()
                    .accessibilityIdentifier("settings-presets-note")
                    .frame(maxWidth: .infinity, alignment: .leading)
                let add = text("new") + "\n" + text("import")
                WorkbenchMenu(text("presetActions"), keyboardFocusable: true) {
                    WorkbenchMenuAction(text("new"), systemImage: "plus") { load(nil) }
                    WorkbenchMenuAction(text("import"), systemImage: "square.and.arrow.down", action: onImport)
                } label: { Image(systemName: "plus") }
                    .accessibilityLabel(add).help(add)
                    .disabled(closeSaveApplied)
                WorkbenchMenu(text("presetActions"), keyboardFocusable: true) {
                    WorkbenchMenuAction(text("export"), systemImage: "square.and.arrow.up") { onExport(chat.state.presets) }
                        .help(workflowText(language, "chat.config.exportHelp"))
                        .disabled(chat.state.presets.isEmpty)
                } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel(text("presetActions")).help(text("presetActions"))
                    .disabled(closeSaveApplied || chat.state.presets.isEmpty)
            }
            if chat.state.presets.isEmpty {
                Text(text("empty"))
                    .foregroundStyle(.workbenchDetail)
            }
            ForEach(chat.state.presets) { preset in
                let selected = editorOpen && editingID == preset.id
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(preset.name).fontWeight(selected ? .semibold : .regular).lineLimit(1).help(preset.name)
                        Text(preset.configuration == nil
                            ? text("promptOnly")
                            : text("withSettings"))
                            .workbenchSettingNote()
                    }
                    Spacer(minLength: 8)
                    Button(text("apply")) {
                        if let sessionID { perform { try chat.applyPreset(preset.id, sessionID: sessionID) } }
                    }
                    .disabled(session == nil || session?.archived == true || session?.contextChoices?.deletedAt != nil || !chat.isLoaded || chat.saveIssue != nil)
                    .accessibilityIdentifier("chat-preset-apply-\(preset.id.uuidString)")
                    WorkbenchMenu {
                        WorkbenchMenuAction(text("edit")) { load(preset) }
                        WorkbenchMenuAction(text("duplicate")) {
                            perform { _ = try chat.copyPreset(preset.id,
                                name: preset.name + text("copySuffix")) }
                        }
                        WorkbenchMenuAction(text("delete"), role: .destructive) {
                            perform { try chat.removePreset(preset.id) }
                            if editingID == preset.id && issue == nil { editorOpen = false }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton)
                        .accessibilityLabel(text("presetActions") + ": " + preset.name)
                }
                .frame(minHeight: WorkbenchDesign.Height.row)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block)
                            .fill(preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.listSelected))
                    }
                }
            }.disabled(closeSaveApplied)
            if editorOpen { editor }
            if let issue { WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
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
                    ChatSettingField(title: text("name"), text: $name, identifier: "chat-preset-name")
                    WorkbenchDivider()
                    ChatSettingRow(title: text("system")) {
                        NativeTextEditor(value: prompt, editEpoch: 0, isEditable: !closeSaveApplied && !saving,
                            accessibilityIdentifier: "chat-preset-prompt", onEdit: { if !closeSaveApplied && !saving { prompt = $0 } },
                            pointSize: CGFloat(preferences.textPointSize))
                            .id("prompt:" + (editingID?.uuidString ?? "new"))
                            .accessibilityLabel(text("system"))
                            .frame(minHeight: CGFloat(preferences.textPointSize) * 6).workbenchInputSurface()
                    }
                    WorkbenchDivider()
                    ChatSettingRow(title: text("selection")) {
                        NativeTextEditor(value: selectionInstruction, editEpoch: 0, isEditable: !closeSaveApplied && !saving,
                            accessibilityIdentifier: "chat-preset-selection", onEdit: { if !closeSaveApplied && !saving { selectionInstruction = $0 } },
                            pointSize: CGFloat(preferences.textPointSize))
                            .id("selection:" + (editingID?.uuidString ?? "new"))
                            .accessibilityLabel(text("selection"))
                            .frame(minHeight: CGFloat(preferences.textPointSize) * 5).workbenchInputSurface()
                    }
                    WorkbenchDivider()
                    ChatSettingSwitch(title: text(editingID == nil ? "capture" : "updateConfiguration"),
                        isOn: $captureConfiguration)
                        .help(editingID == nil ? "" : text("updateConfigurationHelp"))
                        .disabled(session?.configuration == nil)
                    if invalidCapture {
                        Text(text("invalid"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red)
                    }
                }.disabled(closeSaveApplied)
                WorkbenchActionRow(text("restore"), icon: "arrow.uturn.backward", opens: false) { load(original) }
                    .disabled(original == nil || closeSaveApplied)
                    .help(text("restoreHelp"))
                HStack {
                    Spacer(minLength: 0)
                    Button(text("cancel")) { editorOpen = false; draftLoaded = false; issue = nil }
                        .disabled(closeSaveApplied)
                    Button(closeSaveApplied ? CommonText.retrySaving.text(language) : text("save")) {
                        Task {
                            guard !saving else { return }
                            do { try await saveAndFlush() } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
                        }
                    }
                        .disabled(!isAvailable() || !chat.isLoaded || (!closeSaveApplied &&
                            (!validName || invalidCapture || prompt.utf8.count > 65_536 ||
                             selectionInstruction.utf8.count > 16_384 || chat.saveIssue != nil)))
                        .buttonStyle(WorkbenchPrimaryButtonStyle())
                        .accessibilityIdentifier("chat-preset-save")
                }
            }.padding(.top, 8)
        } label: {
            Text(original == nil ? text("create") :
                text("editTitle"))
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
    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatDisplayPreferences) private var preferences
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueArguments: [String: String] = [:]
    @State private var issueCode: String?

    // The read sheet now owns dismissal. Keep the original call signature for its host.
    init(chat: ChatController, sessionID: UUID, sourceAttemptID: UUID,
         onClose _: @escaping () -> Void) {
        self.chat = chat
        self.sessionID = sessionID
        self.sourceAttemptID = sourceAttemptID
    }

    private var session: ChatSession? { chat.state.sessions.first { $0.id == sessionID } }
    private var source: ChatAttempt? { session?.attempts.first { $0.id == sourceAttemptID } }
    private func text(_ key: String, _ english: String = "", _ chinese: String = "") -> String {
        workflowText(language, "chat.config." + key,
            fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? chinese : english)
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); issue = nil; issueCode = nil }
        catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
    private func launch(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action(); issue = nil; issueCode = nil }
            catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
        }
    }
    private func status(_ attempt: ChatAttempt) -> String {
        return workflowText(language, attempt.proposedMediaGeneration
            ? "chat.requestField.response.responseToolCalls" : "chat.status." + attempt.status.rawValue)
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
            if let session, let source {
                WorkbenchScrollView {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
                        Text(text("fixedInput"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        DisclosureGroup(text("input")) {
                            if let user = session.messages.first(where: { $0.id == source.userMessageID }) {
                                Text(text("question") + ": " + user.text)
                                    .textSelection(.enabled)
                            }
                            Text(text("system") + ": " + source.systemPrompt)
                                .textSelection(.enabled)
                            Text(text("mediaPorts") + ": " +
                                 (source.inputs.isEmpty ? "—" : source.inputs.keys.sorted().map { key in
                                     WorkflowCanvasPresentation.portTitle(operationID: source.node.operationID, portID: key,
                                         fallback: key, input: true, language: language)
                                 }.joined(separator: ", ")))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        }
                        ScrollView(.horizontal) {
                            HStack(alignment: .top, spacing: WorkbenchDesign.Space.block) {
                                ForEach(ChatConfigurationActions.answers(in: session, source: source)) { attempt in
                                    answer(attempt, session: session, source: source)
                                }
                            }.padding(.vertical, 4)
                        }
                        Text(text("draft"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        if let originalError = source.issue {
                            Text(text("sourceIssue") + ": " + ChatErrorText.display(originalError, code: source.issueCode, arguments: source.issueArguments ?? [:], language: language))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(alignment: .leading, spacing: 0) {
                    WorkbenchActionRow(text("compareCurrent"), icon: "rectangle.split.2x1", opens: false) {
                        launch { try await ChatConfigurationActions.compareCurrent(source,
                            sessionID: sessionID, chat: chat) }
                    }
                    .disabled(!ChatConfigurationActions.canCompare(session, source: source, chat: chat))
                    .accessibilityIdentifier("chat-comparison-new")
                    .help(text("compareHelp"))
                    WorkbenchDivider()
                    WorkbenchActionRow(CommonText.regenerateWithOriginalSettings.text(language), icon: "arrow.clockwise", opens: false) {
                        launch { try await chat.reproduce(sourceAttemptID, sessionID: sessionID) }
                    }
                    .disabled(!ChatRunAdmission.allowsReplay(session, attempt: source,
                        isRunning: chat.isRunning, hasPendingSave: chat.pendingSaveAttemptID != nil,
                        hasSaveIssue: chat.saveIssue != nil) || !chat.isLoaded)
                    .accessibilityIdentifier("chat-comparison-reproduce")
                    .help(workflowText(language, "chat.clarity.reproduceHelp"))
                }.fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            } else {
                Text(text("missing"))
                    .foregroundStyle(.workbenchDetail)
            }
            if let issue { WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: sessionID) { _, _ in issue = nil }
        .onChange(of: sourceAttemptID) { _, _ in issue = nil }
    }

    private func answer(_ attempt: ChatAttempt, session: ChatSession, source: ChatAttempt) -> some View {
        let selected = session.selectedLeafID == attempt.assistantMessageID
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let minimumColumnWidth = CGFloat(preferences.textPointSize) * 18
        return VStack(alignment: .leading, spacing: 8) {
            Text(attempt.id == source.id ? text("source") :
                text("candidate"))
                .font(.subheadline.weight(selected ? .semibold : .regular))
            Text(status(attempt)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            let descriptor = attempt.node.parameters["modelID"]?.string.flatMap {
                WorkflowModelRoutes.draftChoice(operationID: attempt.node.operationID, modelID: $0)
            }.flatMap { ModelDescriptors.descriptor(for: $0) }
            Text(text("model") + ": " + (descriptor.map { ModelNodeUILocalization.title($0, language: language) } ?? workflowText(language, "chat.clarity.notRecorded")))
            ModelSpecificationFields(descriptor: descriptor, font: nil).workbenchSheetFont(WorkbenchDesign.Font.caption)
                .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
            Text(text("seed") + ": " +
                 (attempt.node.parameters["seed"]?.string ?? "—"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
            DisclosureGroup(text("settings")) {
                ForEach(attempt.node.parameters.keys.sorted().filter {
                    !["modelID", "seed", "messagesJSON", "task", "outputMode"].contains($0)
                }, id: \.self) { key in
                    if let value = attempt.node.parameters[key] {
                        let definition = WorkflowRegistry.standard.operation(attempt.node.operationID)?.definition
                        let field = definition?.fields.first { $0.id == key }
                        let title = field.map { WorkflowCanvasPresentation.fieldTitle(operationID: attempt.node.operationID, field: $0, language: language) } ?? key
                        let choice = field.flatMap { field -> String? in
                            guard case .choice(let options) = field.kind, let raw = value.string, options.contains(raw) else { return nil }
                            return attempt.node.operationID
                        }
                        let display = value.string.map {
                            WorkflowCanvasPresentation.choiceTitle(operationID: choice, fieldID: key, value: $0, language: language)
                        } ?? scalar(value)
                        Text(title + ": " + display).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                    }
                }
            }
            WorkbenchScrollView {
                Text(attempt.answerBody).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(idealHeight: CGFloat(preferences.textPointSize) * 12, maxHeight: CGFloat(preferences.textPointSize) * 18)
            if let issue = attempt.issue {
                WorkbenchIssueText(raw: issue, key: attempt.issueCode, arguments: attempt.issueArguments ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            WorkbenchActionRow(text("choose"), icon: "checkmark", opens: false) {
                perform { try ChatConfigurationActions.choose(attempt, sessionID: sessionID, chat: chat) }
            }
            .disabled(!ChatConfigurationActions.canChoose(session, attempt: attempt, chat: chat))
            .accessibilityIdentifier("chat-comparison-choose-\(attempt.id.uuidString)")
        }
        .padding(12)
        .containerRelativeFrame(.horizontal) { width, _ in
            let pairWidth = (width - WorkbenchDesign.Space.block) / 2
            return pairWidth >= minimumColumnWidth ? pairWidth : width
        }
        .background(palette.ink(selected ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block),
                    in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
