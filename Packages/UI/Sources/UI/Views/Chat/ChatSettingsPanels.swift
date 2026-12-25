import AppKit
import AVFAudio
import DWorkbench
import SwiftUI

private struct OpenWorkbenchSettingsKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String) -> Void)? = nil
}
extension EnvironmentValues {
    var openWorkbenchSettings: (@MainActor (String) -> Void)? {
        get { self[OpenWorkbenchSettingsKey.self] }
        set { self[OpenWorkbenchSettingsKey.self] = newValue }
    }
}

/// The controller computes logical usage (including pending edits) and owns all
/// admission and persistence. This view never opens or changes the selected chat.
struct WorkbenchChatStorageSection: View {
    let chat: ChatController
    var isAvailable: @MainActor () -> Bool = { true }

    var body: some View {
        ChatStorageRows(chat: chat, isAvailable: isAvailable)
            .id(ObjectIdentifier(chat))
    }
}

private struct ChatStorageRows: View {
    let chat: ChatController
    let isAvailable: @MainActor () -> Bool
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchContentVisible) private var visible
    @State private var usage: ChatStorageUsage?
    @State private var expanded = false
    @State private var editing = false
    @State private var draft = ""
    @State private var saving = false
    @State private var readIssue: WorkflowIssue?
    @State private var writeIssue: WorkflowIssue?

    private enum Choice: Hashable { case unlimited, oneGB, fiveGB, custom }
    private static let gb = 1_000_000_000

    private func text(_ key: String) -> String { workflowText(language, "close04.settings." + key) }

    private var choice: Choice {
        guard let bytes = chat.state.storageLimitBytes else { return .unlimited }
        if bytes == Self.gb { return .oneGB }
        if bytes == 5 * Self.gb { return .fiveGB }
        return .custom
    }

    private func size(_ bytes: Int) -> String {
        ByteCountFormatStyle(style: .file, spellsOutZero: false,
            locale: Locale(identifier: language?.effectiveLanguageIdentifier ?? "zh-Hans")).format(Int64(bytes))
    }

    // Decimal GB, with round trips down to one byte. Never round through Double
    // or treat an invalid / overflowing draft as a request for unlimited space.
    private func gigabytes(_ bytes: Int) -> String {
        NSDecimalNumber(decimal: Decimal(bytes) / Decimal(Self.gb)).stringValue
    }

    private var customBytes: Int? {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= 9, parts.count == 1 || !fraction.isEmpty,
              let bytes = Int(String(parts[0]) + fraction + String(repeating: "0", count: 9 - fraction.count)),
              bytes > 0 else { return nil }
        return bytes
    }

    private var hasCustomEdits: Bool {
        editing && draft != (chat.state.storageLimitBytes.map(gigabytes) ?? "")
    }

    private var canChange: Bool {
        isAvailable() && chat.isLoaded && !chat.isBusy && !chat.isDiscarding && !saving &&
            (chat.saveIssue == nil || chat.saveIssueCode == "project.failure.chatRecordSizeLimit")
    }

    // Recompute on publication, when revisiting a retained pane and when
    // inspecting an uncommitted state. Don't encode chat history per keystroke.
    private func refresh() {
        guard visible, isAvailable(), chat.isLoaded else {
            usage = nil
            readIssue = nil
            return
        }
        do {
            usage = try chat.storageUsage()
            readIssue = nil
        } catch {
            usage = nil
            readIssue = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }

    private func choose(_ option: Choice) {
        guard canChange else { return }
        writeIssue = nil
        switch option {
        case .unlimited: save(nil)
        case .oneGB: save(Self.gb)
        case .fiveGB: save(5 * Self.gb)
        case .custom:
            draft = chat.state.storageLimitBytes.map(gigabytes) ?? ""
            editing = true
        }
    }

    private func save(_ bytes: Int?) {
        guard canChange else { return }
        saving = true
        writeIssue = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await persist(bytes)
            } catch {
                writeIssue = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
            }
        }
    }

    private func persist(_ bytes: Int?) async throws {
        guard isAvailable() else {
            let key = "chat.organization.defaults.targetChanged"
            throw WorkflowIssue(workflowText(language, key), code: key)
        }
        defer { refresh() }
        // A rejected *candidate* cap must not look like an exhausted current cap.
        if let bytes, bytes < (try chat.storageUsage()).usedBytes {
            let key = "project.failure.chatRecordSizeLimit"
            throw WorkflowIssue(workflowText(language, key), code: key)
        }
        try await chat.setStorageLimit(bytes: bytes)
        editing = false
    }

    private var usageRow: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            let row = WorkbenchSettingRow(text("spaceUsed")) {
                Text(usage.map { size($0.usedBytes) } ?? "—").monospacedDigit()
            }
            if let usage, let id = usage.largestSessionID,
               let session = chat.state.sessions.first(where: { $0.id == id }) {
                DisclosureGroup(isExpanded: $expanded) {
                    HStack {
                        Text(verbatim: session.title).lineLimit(1).help(session.title)
                        Spacer()
                        Text(size(usage.largestSessionBytes)).monospacedDigit()
                    }.workbenchSettingNote()
                } label: { row }
                .disclosureGroupStyle(WorkbenchDisclosureStyle())
                .onChange(of: expanded) { _, open in if open { refresh() } }
                .accessibilityIdentifier("settings-chat-storage-usage")
            } else {
                row.accessibilityIdentifier("settings-chat-storage-usage")
            }
            if let readIssue { Text(workbenchIssueSummary(readIssue, language: language)).foregroundStyle(.red) }
        }
    }

    private var limitRow: some View {
        let title = text("spaceLimit")
        let customValue = choice == .custom ? chat.state.storageLimitBytes.map { gigabytes($0) + " GB" } : nil
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            WorkbenchSettingRow(title, note: text("limitHelp")) {
                if saving { ProgressView().controlSize(.small) }
                WorkbenchSettingPicker(title, selection: Binding(get: { choice }, set: choose), display: customValue) {
                    WorkbenchChoice(text("unlimited"), value: Choice.unlimited)
                    WorkbenchChoice(text("oneGB"), value: Choice.oneGB)
                    WorkbenchChoice(text("fiveGB"), value: Choice.fiveGB)
                    WorkbenchChoice(text("custom"), value: Choice.custom)
                }
                .accessibilityIdentifier("settings-chat-storage-limit")
                .disabled(!canChange || editing)
            }
            if editing {
                HStack {
                    TextField(title, text: $draft)
                        .textFieldStyle(WorkbenchGlassTextFieldStyle())
                        .accessibilityLabel(title + " (GB)")
                        .accessibilityIdentifier("settings-chat-storage-custom")
                        .disabled(!canChange)
                        .onSubmit { if let customBytes { save(customBytes) } }
                    Text(verbatim: "GB")
                    Button(CommonText.cancelPanel.text(language)) { editing = false; writeIssue = nil }
                        .disabled(saving)
                    Button(workflowText(language, "chat.config.apply")) { if let customBytes { save(customBytes) } }
                        .disabled(!canChange || customBytes == nil)
                }
                if !draft.isEmpty && customBytes == nil {
                    Text(workflowText(language, "workflow.language.form.invalidNumber")).foregroundStyle(.red)
                }
            }
            if let error = chat.saveIssue {
                WorkbenchIssueText(raw: error, key: chat.saveIssueCode, arguments: chat.saveIssueArguments ?? [:])
                    .foregroundStyle(.red)
            } else if let writeIssue {
                Text(workbenchIssueSummary(writeIssue, language: language)).foregroundStyle(.red)
            }
        }
    }

    var body: some View {
        WorkbenchSheetRows {
            usageRow
            limitRow
        }
        .onChange(of: visible && isAvailable() && chat.isLoaded, initial: true) { _, _ in refresh() }
        .onChange(of: chat.state.revision) { _, _ in if !saving { refresh() } }
        .onChange(of: chat.isBusy) { _, busy in if !busy { refresh() } }
        .workbenchCloseProtection(isDirty: hasCustomEdits, isSaving: saving, save: {
            guard let customBytes else {
                let key = "workflow.language.form.invalidNumber"
                throw WorkflowIssue(workflowText(language, key), code: key)
            }
            try await persist(customBytes)
        })
    }
}

/// The controller remains the owner. Settings navigation never creates a session.
struct ChatDefaultsSettingsPanel: View {
    let chat: ChatController
    var isAvailable: @MainActor () -> Bool = { true }
    @Environment(\.dLanguageStore) private var language
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatDisplayPreferences) private var preferences
    @State private var draft = ""
    @State private var loaded = false
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    private func t(_ key: String, _ en: String, _ zh: String) -> String { workflowText(language, "chat.organization." + key, fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? zh : en) }
    var body: some View {
        let pointSize = CGFloat(preferences.textPointSize)
        let title = workflowText(language, "chat.organization.defaults.title")
        let more = workflowText(language, "chat.clarity.more")
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.groupInset) {
            WorkbenchSheetRows {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    WorkbenchSettingRow(title, note: workflowText(language, chat.isTemporary
                        ? "chat.organization.defaults.temporaryScope" : "chat.organization.defaults.appScope")) {
                        WorkbenchMenu(more, keyboardFocusable: true) {
                            WorkbenchMenuAction(workflowText(language, "chat.organization.defaults.discard")) {
                                draft = chat.defaultSystemPrompt
                            }
                            WorkbenchMenuAction(workflowText(language, "chat.organization.defaults.clear")) { draft = "" }
                        } label: { Image(systemName: "ellipsis") }
                            .accessibilityLabel(more).help(more)
                    }
                    NativeTextEditor(value: draft, editEpoch: 0, isEditable: isAvailable(),
                        accessibilityIdentifier: "settings-default-rules", accessibilityLabel: title,
                        onEdit: { draft = $0 }, pointSize: pointSize, contentHeight: (pointSize * 5)...(pointSize * 10),
                        transparentBackground: true, foregroundColor: NSColor(preferences.resolvedAppearance.palette(for: colorScheme).foregroundColor))
                        .workbenchInputSurface()
                    WorkbenchSettingRow(workflowText(language, draft == chat.defaultSystemPrompt
                        ? "chat.organization.defaults.saved" : "chat.organization.defaults.unsaved")) {
                        Button(workflowText(language, "chat.organization.defaults.save")) {
                            do {
                                guard isAvailable() else { return }
                                try chat.setDefaultSystemPrompt(draft)
                                issue = nil
                            } catch {
                                issue = error.localizedDescription
                                issueCode = ChatToolIssue.code(error)
                                issueArguments = ChatToolIssue.arguments(error) ?? [:]
                            }
                        }.disabled(draft == chat.defaultSystemPrompt)
                    }
                    if let issue { Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language)).foregroundStyle(.red) }
                }
            }
            WorkbenchSheetRows {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    Text(workflowText(language, "chat.organization.presets.title")).fontWeight(.semibold)
                    Text(workflowText(language, "chat.organization.presets.scope")).workbenchSettingNote()
                    ChatPresetsManagementPanel(chat: chat, isAvailable: isAvailable, sessionID: chat.state.selectedSessionID)
                }
            }
        }.onAppear { if !loaded { draft = chat.defaultSystemPrompt; loaded = true } }
            .workbenchCloseProtection(isDirty: loaded && draft != chat.defaultSystemPrompt, save: {
                guard isAvailable() else { throw WorkflowIssue(t("defaults.targetChanged", "The workspace changed. Reopen Settings from the intended workspace.", "设置目标已改变，请回到目标工作区后重新打开设置。"), code: "chat.organization.defaults.targetChanged") }
                try chat.setDefaultSystemPrompt(draft)
            })
    }
}

struct ChatPresetsManagementPanel: View {
    let chat: ChatController
    var isAvailable: @MainActor () -> Bool = { true }
    let sessionID: UUID?
    @Environment(\.dLanguageStore) private var language
    @State private var busy = false
    @State private var pending: ChatPresetImportDraft?
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueArguments: [String: String] = [:]
    @State private var issueCode: String?
    private func t(_ key: String, _ en: String, _ zh: String) -> String { workflowText(language, "chat.organization." + key, fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? zh : en) }
    var body: some View {
        VStack(alignment: .leading) {
            ChatPresetsPanel(chat: chat, sessionID: sessionID,
                onImport: { Task { await importFile() } },
                onExport: { values in Task { await export(values) } }, showsHeading: false, isAvailable: isAvailable).disabled(busy)
            if let pending {
                Text(workflowText(language, "chat.importPresetsTitle")).fontWeight(.semibold)
                Text(workflowText(language, "chat.importPresetsNote")).workbenchSettingNote()
                Text(pending.names.joined(separator: "、"))
                VStack(alignment: .trailing) {
                    WorkbenchActionRow(pending.applied ? CommonText.retrySaving.text(language)
                        : workflowText(language, "chat.organization.presets.importConfirm"), icon: "square.and.arrow.down", opens: false) {
                        Task { await commitImport(pending) }
                    }
                    WorkbenchActionRow(workflowText(language, "chat.organization.presets.importCancel"), icon: "xmark", opens: false) {
                        self.pending = nil
                    }.disabled(pending.applied)
                }.disabled(busy)
            }
            if let issue { WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).foregroundStyle(.red) }
        }.workbenchCloseProtection(isDirty: pending?.applied == true, isSaving: busy,
            allowsDiscard: pending?.applied != true, save: {
                if let pending, pending.applied {
                    try await pending.save(chat: chat, isAvailable: isAvailable)
                    self.pending = nil
                }
            })
    }
    private func commitImport(_ draft: ChatPresetImportDraft) async {
        guard !busy else { return }; busy = true; defer { busy = false }
        do { try await draft.save(chat: chat, isAvailable: isAvailable); pending = nil; issue = nil; issueCode = nil }
        catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
    private func importFile() async {
        guard !busy, pending?.applied != true, isAvailable() else { return }; busy = true; defer { busy = false }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, isAvailable() else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, size <= 2_097_152 else { throw WorkflowIssue(t("presets.importLimit", "Preset file must be at most 2 MiB.", "预设文件不能超过 2 MiB。"), code: "chat.organization.presets.importLimit") }
            let data = try Data(contentsOf: url)
            pending = try ChatPresetImportDraft(data); issue = nil; issueCode = nil
        } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
    private func export(_ values: [ChatPromptPreset]) async {
        guard !busy, isAvailable() else { return }; busy = true; defer { busy = false }
        do {
            _ = try ChatPresetFile.encode(values)
            let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
            guard await panel.begin() == .OK, let url = panel.url, isAvailable() else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            _ = try await chat.store.exportChatPresets(values, exportID: UUID(), directory: url,
                name: workflowText(language, "chat.export.presetsPackageName"))
            issue = nil; issueCode = nil
        } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
}

/// A file preview is not an edit. Once committed, retry only persistence and retain
/// its newly assigned identities until saving succeeds, including through close gates.
@MainActor @Observable final class ChatPresetImportDraft {
    let data: Data
    let names: [String]
    private(set) var applied = false
    init(_ data: Data) throws {
        self.names = try ChatPresetFile.decode(data).map(\.name); self.data = data
    }
    func save(chat: ChatController, isAvailable: () -> Bool) async throws {
        guard isAvailable() else {
            throw WorkflowIssue("The workspace changed.", code: "chat.organization.defaults.targetChanged")
        }
        if !applied { try chat.importPresets(data); applied = true }
        try await chat.flush()
        guard isAvailable() else {
            throw WorkflowIssue("The workspace changed.", code: "chat.organization.defaults.targetChanged")
        }
    }
}

struct ChatSpeechSettingsPanel: View {
    let chat: ChatController
    @Environment(\.dLanguageStore) private var language
    @State private var voice = ""
    @State private var rate: Double = 0.5
    @State private var voices: [ChatSystemVoice] = []
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    private func text(_ key: String) -> String { workflowText(language, "chat.organization.voice." + key) }

    var body: some View {
        let locale = Locale(identifier: language?.effectiveLanguageIdentifier ?? "en")
        let range = chat.speech.rateRange
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            Text(text("title")).fontWeight(.semibold)
            WorkbenchSettingRow(text("choice"), note: text("scope")) {
                WorkbenchSettingPicker(text("choice"), selection: Binding(get: { voice }, set: { value in
                    do {
                        if value.isEmpty { try chat.speech.selectSystemDefaultVoice() }
                        else { try chat.speech.selectVoice(id: value) }
                        voice = chat.speech.voiceID ?? ""
                        issue = nil
                    } catch {
                        issue = error.localizedDescription
                        issueCode = ChatToolIssue.code(error)
                        issueArguments = ChatToolIssue.arguments(error) ?? [:]
                    }
                })) {
                    WorkbenchChoice(text("systemDefault"), value: "")
                    WorkbenchChoiceForEach(voices) {
                        WorkbenchChoice($0.name + " · " + (locale.localizedString(forIdentifier: $0.language) ?? $0.language), value: $0.id)
                    }
                }
            }
            if let selected = voices.first(where: { $0.id == voice }) {
                DisclosureGroup(CommonText.technicalInformation.text(language)) { Text(selected.language).textSelection(.enabled) }
            }
            WorkbenchDivider()
            WorkbenchSettingRow(text("rate")) {
                WorkbenchSettingSlider(title: text("rate"), value: rate,
                    range: Double(range.lowerBound)...Double(range.upperBound)) { value in
                    do {
                        try chat.speech.setRate(Float(value))
                        rate = Double(chat.speech.rate)
                        issue = nil
                    } catch {
                        issue = error.localizedDescription
                        issueCode = ChatToolIssue.code(error)
                        issueArguments = ChatToolIssue.arguments(error) ?? [:]
                    }
                }
            }
            if let issue { Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language)).foregroundStyle(.red) }
        }.onAppear { voices = chat.speech.availableVoices; voice = chat.speech.voiceID ?? ""; rate = Double(chat.speech.rate) }
            .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)) { _ in voices = chat.speech.availableVoices }
    }
}

struct ChatSearchCredentialsPanel: View {
    let chat: ChatController
    var isAvailable: @MainActor () -> Bool = { true }
    @Environment(\.dLanguageStore) private var language
    @State private var busy = false
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    private func t(_ key: String, _ en: String, _ zh: String) -> String { workflowText(language, "chat.organization." + key, fallback: language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? zh : en) }
    var networkNote: String? = nil
    var body: some View {
        let more = workflowText(language, "chat.clarity.more")
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            Text(workflowText(language, "chat.organization.credentials.title")).fontWeight(.semibold)
            if let networkNote { Text(networkNote).workbenchSettingNote() }
            Text(workflowText(language, "chat.organization.credentials.scope")).workbenchSettingNote()
            ForEach([ChatSearchProvider.brave, .bocha], id: \.self) { provider in
                let configured = chat.configuredSearchProviders.contains(provider)
                if provider != .brave { WorkbenchDivider() }
                WorkbenchSettingRow(provider == .brave ? "Brave Search" : "Bocha Web Search",
                    note: workflowText(language, configured ? "chat.organization.credentials.connected" : "chat.organization.credentials.disconnected")) {
                    HStack {
                        Button(workflowText(language, "chat.organization.credentials.choose")) { Task { await choose(provider) } }
                            .buttonStyle(.plain)
                        if configured {
                            WorkbenchMenu(more, keyboardFocusable: true) {
                                WorkbenchMenuAction(workflowText(language, "chat.organization.credentials.remove")) {
                                    guard isAvailable(), !busy, !chat.isToolRunning else { return }
                                    chat.removeSearchCredential(provider)
                                }.help(workflowText(language, "chat.organization.credentials.removeHelp"))
                            } label: { Image(systemName: "ellipsis") }
                                .accessibilityLabel(more).help(more)
                        }
                    }.disabled(busy || chat.isToolRunning)
                }
            }
            if let issue { Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language)).foregroundStyle(.red) }
        }
    }
    private func choose(_ provider: ChatSearchProvider) async {
        guard !busy, !chat.isToolRunning, isAvailable() else { return }; busy = true; defer { busy = false }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = t("credentials.fileHelp", "Choose a plain-text file containing only your API key, without a trailing newline.", "选择仅含您本人 API 密钥、末尾无换行的本地纯文本文件。")
        guard await panel.begin() == .OK, let url = panel.url, isAvailable() else { return }
        do { try chat.configureSearchCredential(url, provider: provider); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
}
