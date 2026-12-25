import DWorkbench
import SwiftUI

/// Selection uses the same published versions as Canvas. Browsing does not pin,
/// import, hash, or mutate assets; adoption uses the existing verified attachment API.
struct ChatProjectAttachmentChoice: Identifiable {
    let name: String
    let reference: WorkflowAssetReference
    let instanceID: UUID
    var id: UUID { reference.assetID }

    static func load(from store: ProjectStore) async throws -> [Self] {
        let manifest = await store.snapshot()
        let state = try await store.workflowState()
        guard let archive = state.archive else { throw WorkflowIssue(state.readOnlyReason ?? "Project assets unavailable", code: state.readOnlyCode ?? "workflow.readOnly.workflow", arguments: state.readOnlyArguments ?? [:]) }
        return manifest.assets.compactMap { asset in
            guard let record = archive.assets.first(where: { $0.reference.assetID == asset.id }),
                  [.text, .image, .video, .document].contains(record.reference.kind) else { return nil }
            return Self(name: asset.name, reference: record.reference, instanceID: manifest.effectiveInstanceID)
        }
    }

    @MainActor func adopt(in chat: ChatController, sessionID: UUID, from source: ProjectStore? = nil) async throws {
        let activity = try chat.beginExternalActivity()
        defer { chat.endExternalActivity(activity) }
        let source = source ?? chat.store
        let manifest = await source.snapshot()
        guard manifest.effectiveInstanceID == instanceID, manifest.id == reference.projectID,
              chat.state.selectedSessionID == sessionID else {
            throw WorkflowIssue("Return to the original conversation and project.", code: "chat.error.returnToOriginalProjectConversation")
        }
        try Task.checkCancellation()
        _ = try await chat.addSharedAttachment(reference, from: source, name: name, sessionID: sessionID)
    }
}

/// The library sheet cannot require a drop onto the inactive window behind it.
/// This explicit adoption uses the same authorized Store and attachment boundary.
struct ChatLibraryAttachmentButton: View {
    let chat: ChatController
    let sessionID: UUID
    let source: ProjectStore
    let choice: ChatProjectAttachmentChoice
    let isCurrent: () -> Bool
    @Environment(\.dLanguageStore) private var copyLanguage
    let wording: (String, String) -> String
    let onAdopted: () -> Void
    @State private var task: Task<Void, Never>?
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]

    var body: some View {
        VStack {
            Button(workflowText(copyLanguage, "chat.projectAttachmentSheet.addToCurrentChatDraft")) {
                guard task == nil else { return }
                task = Task { @MainActor in
                    defer { task = nil }
                    do {
                        guard isCurrent() else { throw WorkflowIssue("Return to the original conversation.", code: "chat.error.returnToOriginalConversation") }
                        try await choice.adopt(in: chat, sessionID: sessionID, from: source)
                        try Task.checkCancellation()
                        onAdopted()
                    } catch is CancellationError {} catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
                }
            }.disabled(task != nil).accessibilityIdentifier("library-asset-to-chat")
            if let issue { WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).foregroundStyle(.red).textSelection(.enabled) }
        }.onDisappear { task?.cancel() }
    }
}

struct ChatProjectAttachmentSheet: View {
    let chat: ChatController
    let sessionID: UUID
    var resolveSession: (() throws -> UUID)? = nil
    @Environment(\.dLanguageStore) private var copyLanguage
    let wording: (String, String) -> String
    let close: () -> Void
    @State private var choices: [ChatProjectAttachmentChoice] = []
    @State private var selected: UUID?
    @State private var loaded = false
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            List(selection: $selected) {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
                    Text(workflowText(copyLanguage, "chat.projectAttachmentSheet.chooseAPublishedTextImageVideoOrDocumentVersionIt"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    if !loaded { ProgressView() }
                    else if choices.isEmpty {
                        Text(workflowText(copyLanguage, "chat.projectAttachmentSheet.noSupportedPublishedAssetsInThisProject"))
                    }
                    if let issue {
                        WorkbenchIssueText(raw: issue, key: issueCode, arguments: issueArguments).foregroundStyle(.red).textSelection(.enabled)
                    }
                }.selectionDisabled(true).listRowSeparator(.hidden).listRowBackground(Color.clear)
                ForEach(choices) { choice in
                    VStack(alignment: .leading) {
                        Text(choice.name).fontWeight(selected == choice.id ? .semibold : .regular).help(choice.name)
                        Text(WorkflowCanvasPresentation.kind(choice.reference.kind, language: copyLanguage))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        DisclosureGroup(CommonText.technicalInformation.text(copyLanguage)) {
                            Text(choice.reference.version.uuidString).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        }
                    }.tag(choice.id)
                        .workbenchListRow(selected: selected == choice.id)
                }
            }.workbenchListStyle().accessibilityIdentifier("chat-project-attachments")
            Button(workflowText(copyLanguage, "chat.projectAttachmentSheet.addToDraft")) {
                guard task == nil, let choice = choices.first(where: { $0.id == selected }) else { return }
                task = Task { @MainActor in
                    defer { task = nil }
                    do {
                        let target = try resolveSession?() ?? sessionID
                        try await choice.adopt(in: chat, sessionID: target)
                        try Task.checkCancellation()
                        close()
                    }
                    catch is CancellationError {} catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
                }
            }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                .disabled(task != nil || selected == nil)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("chat-project-attachment-add")
        }.workbenchSheetTextPadding()
            .workbenchCloseProtection(isDirty: false, isSaving: task != nil)
            .task {
                do { choices = try await ChatProjectAttachmentChoice.load(from: chat.store) }
                catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
                loaded = true
            }
            .onDisappear { task?.cancel() }
    }
}
