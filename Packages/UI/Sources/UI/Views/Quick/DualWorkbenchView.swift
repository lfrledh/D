import AppKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

// The app shell lives outside UI. Keep the styling tokens and preferences here.
public extension View {
    func workbenchStartupPrimaryButton() -> some View {
        buttonStyle(WorkbenchPrimaryButtonStyle())
    }

    @MainActor func workbenchEngineNoticeFont(model: WorkbenchModel?) -> some View {
        workbenchSheetFont(WorkbenchDesign.Font.caption)
            .environment(\.chatDisplayPreferences, model?.chatDisplaySettings.preferences ?? ChatDisplayPreferences())
    }
}

enum PicturePrompt {
    // Transform a copy only after the exact source answer has been checked.
    static func plain(_ text: String) -> String {
        var fence: (Character, Int)?
        return text.components(separatedBy: "\n").map { line in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let first = trimmed.first, first == "~" || first == "`" {
                let run = trimmed.prefix(while: { $0 == first }).count
                if run >= 3 {
                    if let (symbol, length) = fence {
                        if first == symbol && run >= length && trimmed.dropFirst(run).allSatisfy(\.isWhitespace) { fence = nil }
                    } else { fence = (first, run) }
                    return line
                }
            }
            guard fence == nil, !line.hasPrefix("    "), !line.hasPrefix("\t") else { return line }
            return line.replacingOccurrences(of: #"^([ ]{0,3})(?:#{1,6}|[-*>]|[0-9]+\.)[ \t]+"#,
                with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"((`+).*?\2)|\*\*(?=\S)(.+?)(?<!\s)\*\*|(?<!\w)__(?=\S)(.+?)(?<!\s)__(?!\w)"#, with: "$1$3$4", options: .regularExpression)
        }.joined(separator: "\n")
    }

    static func height(_ text: String) -> CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .body)
        let measured = (text as NSString).boundingRect(with: CGSize(width: 494, height: 240),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return 206 + min(12 * ceil(font.ascender - font.descender + font.leading), max(64, ceil(measured.height)))
    }
}

enum FirstModelChoice {
    static func canAutoSelect(transfer: Bool, verifying: Bool, picker: Bool, awaitingDismissal: Bool) -> Bool {
        !transfer && !verifying && !picker && !awaitingDismissal
    }

    static func unique(_ installed: [String: Int]) -> String? {
        let available = installed.filter { $0.value > 0 }
        guard available.count == 1, let only = available.first, only.value == 1 else { return nil }
        return only.key
    }
}

/// Two peers share real services and assets; navigation does not own inference.
public struct DualWorkbenchView: View {
    public enum Entry: String, CaseIterable { case quick, workflow }
    let model: WorkbenchModel
    let automaticQuickModel: WorkbenchModel
    let automaticQuick: QuickGenerationController
    private let automaticWorkspace: Bool
    private var projectOwners: [ProjectSession] {
        model.projectSession === automaticQuickModel.projectSession ? [model.projectSession] : [model.projectSession, automaticQuickModel.projectSession]
    }
    @State private var quickPreviewSelections: [String: [QuickCategory: WorkflowAssetReference]] = [:]
    private var useProjectQuick: Bool {
        get { model.usesProjectQuick }
        nonmutating set { model.usesProjectQuick = newValue }
    }
    @State private var pickerState = SharedLibraryBrowserState()
    @State private var modelPickerCategory: QuickCategory?
    @State private var quickSelectionToken = UUID()
    @State private var canvasTransferToken = UUID()
    private var quickUsesTemporaryChat: Bool { quick.category == .text && quick.textPresentation == .chat && automaticQuickModel.temporaryChatModel != nil }
    private var usesTemporaryChat: Bool { entry == .quick && quickUsesTemporaryChat }
    private var chatModel: WorkbenchModel { quickUsesTemporaryChat ? (automaticQuickModel.temporaryChatModel ?? quickModel) : quickModel }
    private var selectionModel: WorkbenchModel { usesTemporaryChat ? chatModel : quickModel }
    private var chat: ChatController? { chatModel.projectSession.chat }
    @State private var temporaryChatChanging = false
    private func captureChatReading() {
        guard entry == .quick, quick.category == .text, quick.textPresentation == .chat,
              let chat else { return }
        chatModel.readingState(for: chat).capture(chat)
    }
    private func changeTemporaryChat() {
        guard !temporaryChatChanging else { return }
        captureChatReading()
        temporaryChatChanging = true
        Task { @MainActor in
            defer { temporaryChatChanging = false }
            do {
                if automaticQuickModel.temporaryChatModel == nil { try await automaticQuickModel.startTemporaryChat() }
                else { try await automaticQuickModel.endTemporaryChat() }
            } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
    }
    private var quick: QuickGenerationController {
        useProjectQuick ? (model.projectSession.projectQuick ?? automaticQuick) : automaticQuick
    }
    private var quickModel: WorkbenchModel {
        useProjectQuick && model.projectSession.projectQuick != nil ? model : automaticQuickModel
    }
    private var quickOwnerIsChanging: Bool {
        quickModel.projectSession.isChangingProject || (useProjectQuick && model.projectSession.isChangingProject)
    }
    let library: ModelLibraryModel
    let nodeTags: ModelNodeTagStore
    let metadata: SharedLibraryStore?
    let metadataIssue: WorkflowIssue?
    @State private var cachedProjects: [ProjectManifest] = []
    private var projects: [ProjectManifest] {
        SharedLibraryProjection.currentProjects([automaticQuickModel.manifest, model.manifest].compactMap { $0 },
                                                cached: cachedProjects)
    }
    @State private var libraryMetadata: [String: ProjectAssetMetadataSnapshot] = [:]
    @State private var libraryRefreshGeneration = UUID()
    @State private var fullLibraryState = SharedLibraryBrowserState()
    @State private var canvasLibraryStates: [WorkflowCanvasLibraryMode:SharedLibraryBrowserState] =
        Dictionary(uniqueKeysWithValues: [WorkflowCanvasLibraryMode.nodes,.programs,.assets,.text,.image,.video,.audio,.data].map { ($0,SharedLibraryBrowserState()) })
    private struct LibraryNavigationState {
        let modes: [WorkflowCanvasLibraryMode: SharedLibraryBrowserState]
        let full: SharedLibraryBrowserState
    }
    @State private var libraryNavigationOwner: UUID?
    @State private var libraryNavigationHistory: [UUID: LibraryNavigationState] = [:]
    @State private var libraryNavigationOrder: [UUID] = []
    private func changeLibraryNavigationOwner(_ next: UUID?) {
        guard next != libraryNavigationOwner else { return }
        if let old = libraryNavigationOwner {
            libraryNavigationHistory[old] = .init(modes: canvasLibraryStates, full: fullLibraryState)
            libraryNavigationOrder.removeAll { $0 == old }; libraryNavigationOrder.append(old)
        }
        if let next, let saved = libraryNavigationHistory[next] {
            canvasLibraryStates = saved.modes; fullLibraryState = saved.full
        } else {
            canvasLibraryStates = Dictionary(uniqueKeysWithValues: [WorkflowCanvasLibraryMode.nodes,.programs,.assets,.text,.image,.video,.audio,.data].map { ($0,SharedLibraryBrowserState()) })
            fullLibraryState = SharedLibraryBrowserState()
        }
        libraryNavigationOwner = next
        while libraryNavigationOrder.count > 4 { libraryNavigationHistory.removeValue(forKey: libraryNavigationOrder.removeFirst()) }
    }
    @State private var pendingLegacyPreview:SharedLibraryBrowserEntry?
    @State private var compactLibraryState = SharedLibraryBrowserState()
    @State private var previewAsset: LibraryAssetPreview?
    private struct FilesRoute: Identifiable {
        let store: ProjectStore
        let instanceID: UUID
        let assetID: UUID?
        var id: String { instanceID.uuidString + (assetID?.uuidString ?? "project") }
    }
    @State private var filesRoute: FilesRoute?
    @State private var pendingFilesRoute: FilesRoute?
    private enum LibraryDestination { case asset(LibraryAssetPreview), info(SharedLibraryBrowserEntry), models, modelSelection(@MainActor () -> Void) }
    @State private var pendingLibraryDestination: LibraryDestination?
    @State private var returnToLibrary = false
    @State private var libraryInfo: SharedLibraryBrowserEntry?
    private struct LibraryAssetPreview: Identifiable {
        let store: ProjectStore
        let reference: WorkflowAssetReference
        let chatTarget: ChatController?
        let chatSessionID: UUID?
        let chatChoice: ChatProjectAttachmentChoice?
        var id: WorkflowAssetReference { reference }
    }
    @State private var quickLibraryProjection = SharedLibraryProjectionCache()
    @State private var canvasLibraryProjection = SharedLibraryProjectionCache()
    private func libraryOwner(forCanvas: Bool) -> WorkbenchModel { forCanvas ? canvasModel : selectionModel }
    private func libraryProjection(forCanvas: Bool) -> SharedLibraryProjectionCache {
        forCanvas ? canvasLibraryProjection : quickLibraryProjection
    }
    private func libraryEntries(forCanvas: Bool) -> [SharedLibraryBrowserEntry] {
        let owner = libraryOwner(forCanvas: forCanvas).projectSession
        return libraryProjection(forCanvas: forCanvas).entries(models: owner.explicitModelChoices,
            readiness: owner.explicitModelReadiness,
            tools: canvasModel.projectSession.workflow?.tools ?? [], projects: projects, language: language, metadata: libraryMetadata, tags: nodeTags)
    }

    @State private var commandScope = WorkbenchCommandScope()
    @State private var windowFullScreen = false
    @State private var sidebarState = WorkbenchSidebarState()
    @Environment(\.isEnabled) private var controlsEnabled
    private struct PendingPicture {
        let owner: ObjectIdentifier
        let source: ObjectIdentifier
        let session: ChatSession
        let temporary: Bool
        var intent: UUID
        var generation: UInt64
        let originals: [QuickDraft]
        let navigation: QuickNavigationState?
        var text: String
    }
    @State private var pictureCheck: UUID?
    // The transfer owns this visit, even if the picker is cancelled or a
    // download needs an explicit return. Do not race a second automatic bind.
    @State private var pictureVisit: ObjectIdentifier?
    @State private var pictureSubmitted = false
    @State private var pendingPicture: PendingPicture?
    @State private var pictureConfirmation: PendingPicture?

    private func showPicturePrompt(_ text: String, messageID: UUID?) {
        guard entry == .quick, controlsEnabled, quick.category == .text, !quickOwnerIsChanging,
              !quick.isRunning, !quick.isImporting, quick.pendingSaveRunID == nil, quick.saveIssue == nil,
              let chat, let session = chat.selectedSession, !text.isEmpty else { return }
        if let messageID {
            guard let message = session.messages.first(where: { $0.id == messageID && $0.role == .assistant }),
                  let attempt = chat.transcriptAttempt(message.attemptID, in: session), attempt.status == .completed,
                  attempt.languageEnd?.interrupted != true, ChatContextCommands.canAdopt(attempt, in: chat),
                  ChatMessageContent.answerText(message: message, attempt: attempt,
                      selectedAnswer: session.selectedAnswer(messageID: messageID)).utf8.elementsEqual(text.utf8)
            else { return }
        } else if ChatImageSuggestion.prompt(session.draft) != text { return }
        pendingPicture = nil
        let request = PendingPicture(owner: ObjectIdentifier(quick), source: ObjectIdentifier(chat),
            session: session, temporary: chat.isTemporary, intent: navigationIntent,
            generation: quick.modelSelectionGeneration, originals: quick.state.drafts,
            navigation: quick.state.navigation, text: messageID == nil ? text : PicturePrompt.plain(text))
        pictureConfirmation = request
    }

    private func matchesSource(_ pending: PendingPicture) -> Bool {
        let owner = pending.temporary ? automaticQuickModel.temporaryChatModel : quickModel
        guard let source = owner?.projectSession.chat else { return false }
        return pending.owner == ObjectIdentifier(quick) && pending.source == ObjectIdentifier(source)
            && pending.temporary == source.isTemporary && !source.isDiscarding
            && source.selectedSession == pending.session && entry == .quick && !quickOwnerIsChanging
            && !quick.isRunning && !quick.isImporting && quick.saveIssue == nil && quick.pendingSaveRunID == nil
            && navigationIntent == pending.intent && quick.modelSelectionGeneration == pending.generation
    }

    private func beginPictureTransfer(_ pendingPicture: PendingPicture) {
        guard matchesSource(pendingPicture), quick.category == .text,
              quick.textPresentation == .chat, usesTemporaryChat == pendingPicture.temporary,
              quick.state.navigation == pendingPicture.navigation, quick.state.drafts == pendingPicture.originals
        else { self.pendingPicture = nil; return }
        pictureCheck = nil
        var transfer = pendingPicture
        pictureVisit = ObjectIdentifier(quick)
        pictureSubmitted = false
        selectCategory(.image)
        transfer.generation = quick.modelSelectionGeneration
        self.pendingPicture = transfer
        applyPicturePrompt()
    }

    private func applyPicturePrompt() {
        guard let pendingPicture else { return }
        guard matchesSource(pendingPicture), quick.category == .image else { self.pendingPicture = nil; return }
        guard let draft = quick.draft, let id = draft.node.parameters["modelID"]?.string, !id.isEmpty else {
            let token = UUID(), owner = quickModel.projectSession
            pictureCheck = token
            Task { @MainActor in
                let current: @MainActor @Sendable () -> Bool = {
                    pictureCheck == token && self.pendingPicture?.intent == pendingPicture.intent &&
                        matchesSource(pendingPicture) && quick.category == .image &&
                        quick.state.drafts == pendingPicture.originals && quickModel.projectSession === owner &&
                        owner.currentStore === quick.store && !libraryVisible && !library.isPresented
                }
                if library.snapshot == nil { await library.refresh() }
                var handingOff = false
                defer {
                    if pictureCheck == token {
                        pictureCheck = nil
                        if !handingOff, self.pendingPicture?.intent == pendingPicture.intent { self.pendingPicture = nil }
                    }
                }
                guard current() else { return }
                let choices = await owner.verifiedPictureInstallations(prompt: pendingPicture.text, isCurrent: current)
                guard current(), !Task.isCancelled else { return }
                guard let choices, choices.count == 1, let (identity, file) = choices.first,
                      !library.isAwaitingExplicitReturn(identity),
                      let operation = library.catalog.first(where: { $0.workflowIdentity == identity })?.workflowProfileID,
                      owner.workflowSelection(operation: operation, manual: identity).installation == file else {
                    handingOff = true
                    openModelChoices(.image)
                    return
                }
                do {
                    let commit = try prepareQuickSelection(quick, operation: operation, identity: identity, installation: file)
                    guard current() else { return }
                    self.pendingPicture = nil
                    if !commit() { throw WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged") }
                } catch {
                    self.pendingPicture = nil
                    issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed")
                }
            }
            return
        }
        self.pendingPicture = nil
        if let original = pendingPicture.originals.first(where: { $0.id == draft.id }), original != draft {
            issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
            return
        }
        let owner = quickModel.projectSession
        let operation = draft.node.operationID
        let token = UUID()
        let before = owner.workflowSelection(operation: operation, manual: id).installation
        let selected = owner.workflowInstallationID(for: id)
        pictureCheck = token
        Task { @MainActor in
            let ok = await owner.verifyPictureTarget(id)
            guard pictureCheck == token else { return }
            pictureCheck = nil
            guard !Task.isCancelled, matchesSource(pendingPicture), quick.category == .image,
                  quick.draft == draft, quickModel.projectSession === owner, owner.currentStore === quick.store,
                  owner.workflowInstallationID(for: id) == selected else { return }
            let now = owner.workflowSelection(operation: operation, manual: id)
            guard before == now.installation else { return }
            guard ok, now.blocker == nil, owner.supportsQuick(operationID: operation,
                    identity: id, category: .image, conversation: false) else {
                self.pendingPicture = pendingPicture
                if !libraryVisible && !library.isPresented { openModelChoices(.image) }
                return
            }
            do { _ = try quick.transferImagePrompt(pendingPicture.text, to: draft, installation: now.installation) }
            catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
    }

    private func selectCategory(_ category: QuickCategory) {
        guard controlsEnabled, !quickOwnerIsChanging, quick.category != category else { return }
        captureChatReading(); quick.selectCategory(category)
        #if DEBUG
        WorkbenchCategoryUpdateProbe.phase("category-changed")
        #endif
    }
    private var entry: Entry { model.workbenchEntry }
    #if DEBUG
    private var testNavigationObserver: ((@escaping (Entry) -> Void) -> Void)?
    func testingInitialEntry(_ mode: Entry, observeNavigation: ((@escaping (Entry) -> Void) -> Void)? = nil) -> Self {
        var view = self
        model.workbenchEntry = mode
        view.testNavigationObserver = observeNavigation
        return view
    }
    #endif
    private var navigationIntent: UUID { model.navigationIntent }
    @State private var previewNavigationRequest = UUID()
    @State private var libraryVisible = false
    @State private var expandedLibraryMode: WorkflowCanvasLibraryMode? = .nodes
    @State private var expandedLibraryForCanvas = false
    @State private var expandedContainerNavigation: WorkflowContainerNavigation?
    @State private var expandedLibraryContext: WorkflowLibraryContext?
    @State private var clearExpandedContext: () -> Void = {}
    private func workspaceDisplayName(_ owner: WorkbenchModel) -> String {
        if automaticWorkspace && owner === automaticQuickModel { return CommonText.quickGeneration.text(language) }
        if owner === automaticQuickModel.temporaryChatModel { return t("temporary") }
        return owner.manifest?.name ?? t("workspace")
    }
    private var quickImportTitle: String { automaticWorkspace && quickModel === automaticQuickModel ? layoutText(language, "independent") : (quickModel.manifest?.name ?? "—") }
    private var displayedOwner: WorkbenchModel { entry == .workflow ? canvasModel : chatModel }
    private var displayedTitle: String {
        if usesTemporaryChat { return layoutText(language, "temporary") }
        return model.manifest?.name ?? layoutText(language, "independent")
    }
    private var expandedLibraryNavigation: WorkflowContainerNavigation? {
        guard expandedLibraryForCanvas, let navigation = expandedContainerNavigation else { return nil }
        return .init(reveal: { context in expandedLibraryContext = context }, source: { call in
            libraryVisible = false; navigation.source(call)
        })
    }
    private func openLibrary(_ mode: WorkflowCanvasLibraryMode?, forCanvas: Bool, context: WorkflowLibraryContext? = nil, clearContext: @escaping () -> Void = {}) {
        expandedLibraryContext = context; clearExpandedContext = clearContext
        if let mode, let state = canvasLibraryStates[mode] {
            if let type = mode.resourceCategory { state.scope = .assets(type) }
            else { state.scope = .kind(mode == .nodes ? .model : .program) }
        } else { fullLibraryState.scope = .assets(.all) }
        expandedLibraryMode = mode; expandedLibraryForCanvas = forCanvas
        modelPickerCategory = nil; libraryVisible = true
        Task { await refreshLibrary(checkModels: false) }
    }
    private struct SelectionOpportunity: Equatable {
        var project: ObjectIdentifier
        var controller: ObjectIdentifier
        var session: UUID?
        var category: QuickCategory
        var resources: [String]
        var choices: [String]
        var verified: [String]
        var draft: String?
    }

    private var pendingSettingsOperation: String? {
        guard quick.category != .text || quick.textPresentation == .single else { return nil }
        if pendingPicture != nil && quick.category == .image { return nil }
        return quick.pendingSettingsOperation
    }

    private var selectionOpportunity: SelectionOpportunity? {
        guard entry == .quick, quick.isLoaded, !quickOwnerIsChanging, !temporaryChatChanging,
              pendingSettingsOperation == nil,
              !quick.isRunning, quick.pendingSaveRunID == nil,
              FirstModelChoice.canAutoSelect(transfer: pendingPicture != nil || (quick.category == .image && pictureVisit == ObjectIdentifier(quick)), verifying: pictureCheck != nil,
                  picker: libraryVisible || library.isPresented, awaitingDismissal: pendingLibraryDestination != nil),
              library.snapshot != nil, (quickModelIdentity ?? "").isEmpty else { return nil }
        let owner = selectionModel.projectSession
        if quick.category == .text {
            guard quick.textPresentation == .chat, let chat, chat.isLoaded, !chat.isRunning,
                  chat.pendingSaveAttemptID == nil, chat.saveIssue == nil else { return nil }
            if let session = chat.selectedSession {
                guard session.messages.isEmpty, session.configuration == nil, !session.archived,
                      session.contextChoices?.deletedAt == nil else { return nil }
            }
        }
        return SelectionOpportunity(project: ObjectIdentifier(owner), controller: ObjectIdentifier(quick),
            session: chat?.state.selectedSessionID, category: quick.category, resources: installationStates,
            choices: owner.explicitModelChoices.map(\.id),
            verified: owner.explicitModelReadiness.filter { $0.value == .available }.keys.sorted(), draft: quick.draft?.id)
    }

    private func chooseOnlyInstalledModel() async {
        guard let intent = selectionOpportunity, let snapshot = library.snapshot else { return }
        let owner = selectionModel.projectSession, store = owner.currentStore, currentChat = chat
        var operations: [String: String] = [:], counts: [String: Int] = [:]
        for entry in libraryEntries(forCanvas: false) {
            guard case .operation(_, let identity?) = entry.selection,
                  let operation = SharedModelLibraryCard.functions(entry).first(where: {
                    owner.supportsQuick(operationID: $0.id, identity: identity, category: intent.category,
                                        conversation: intent.category == .text)
                  }) else { continue }
            counts[identity] = snapshot.runnableResources(identity: identity).count
            operations[identity] = operation.id
        }
        guard let id = FirstModelChoice.unique(counts), !library.isAwaitingExplicitReturn(id), let operation = operations[id],
              let installation = snapshot.uniqueRunnableResource(identity: id)?.record.id else { return }
        let previous = owner.workflowInstallationID(for: id)
        guard previous == nil || previous == installation else { return }
        await owner.checkExplicitModelReadiness(for: [id])
        guard previous == owner.workflowInstallationID(for: id), !library.isAwaitingExplicitReturn(id), !Task.isCancelled, intent == selectionOpportunity, owner.currentStore === store,
              chat === currentChat, owner.explicitModelReadiness[id] == .available,
              library.snapshot?.uniqueRunnableResource(identity: id)?.record.id == installation else { return }
        do {
            try selectModel(operation: operation, identity: id, chatOnly: intent.category == .text)
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }

    private func pickerTitle(_ category: QuickCategory) -> String {
        switch category {
        case .image: workflowText(language, "start.picker.image")
        case .video: workflowText(language, "start.picker.video")
        case .audio: workflowText(language, "start.picker.audio")
        case .text: workflowText(language, "start.picker.text")
        }
    }

    private func pickerReason(_ entry: SharedLibraryBrowserEntry) -> String? {
        guard let category = modelPickerCategory, case .operation(_, let identity?) = entry.selection else { return nil }
        let owner = selectionModel.projectSession
        if owner.explicitModelChecking.contains(identity) {
            return workflowText(language, "state.model.checkingFiles")
        }
        var reason: ProjectSession.QuickUnavailableReason = .incompatibleOperation
        for operation in SharedModelLibraryCard.functions(entry)
            where pendingSettingsOperation == nil || pendingSettingsOperation == operation.id {
            guard let item = owner.quickUnavailableReason(operationID: operation.id, identity: identity,
                category: category, conversation: category == .text && quick.textPresentation == .chat) else { return nil }
            if reason == .incompatibleOperation { reason = item }
        }
        return workflowText(language, "start.picker." + String(describing: reason))
    }

    private func focusAddedResource(_ resource: ModelResourceID, picker: SharedLibraryBrowserState, intent: UUID) {
        let owner = selectionModel.projectSession
        Task {
            await refreshLibrary(checkModels: false)
            guard libraryVisible, !expandedLibraryForCanvas, picker === pickerState, navigationIntent == intent,
                  selectionModel.projectSession === owner, let snapshot = library.snapshot else { return }
            for entry in libraryEntries(forCanvas: false) {
                guard case .operation(_, let id?) = entry.selection,
                      snapshot.runnableResources(identity: id).contains(where: { $0.id == resource }) else { continue }
                picker.setDraftQuery(.init())
                picker.scope = .all
                picker.selectedKeys = [entry.id]
                picker.focusedKey = entry.id
                if pickerReason(entry) == nil { await owner.checkExplicitModelReadiness(for: [id]) }
                return
            }
        }
    }

    private func openModelChoices(_ category: QuickCategory) {
        expandedLibraryMode = .nodes; expandedLibraryForCanvas = false; expandedLibraryContext = nil; clearExpandedContext = {}
        pickerState = SharedLibraryBrowserState()
        pickerState.modelPathMigrated = true
        pickerState.modelModality = CreatorMode(rawValue: category.rawValue)
        modelPickerCategory = category; libraryVisible = true
    }

    private func pickerDemand(in snapshot: ModelLibrarySnapshot) -> Set<String> {
        guard libraryVisible, let category = modelPickerCategory, !expandedLibraryForCanvas else { return [] }
        let owner = selectionModel.projectSession
        let conversation = category == .text && quick.textPresentation == .chat
        let pending = libraryEntries(forCanvas: false).compactMap { entry -> String? in
            guard case .operation(_, let id?) = entry.selection,
                  (owner.explicitModelReadiness[id] ?? .unknown) == .unknown,
                  !owner.explicitModelChecking.contains(id),
                  snapshot.uniqueRunnableResource(identity: id) != nil,
                  SharedModelLibraryCard.functions(entry).contains(where: {
                      owner.supportsQuick(operationID: $0.id, identity: id, category: category, conversation: conversation)
                  }) else { return nil }
            return id
        }
        return Set(pending)
    }
    @State private var projectsVisible = false
    @State private var languageVisible = false
    @State private var settingsVisible = false
    @State private var settingsSection = "appearance"
    @Binding private var settingsRequest: UUID?
    private let windowHasSheet: Bool
    private struct SettingsContext {
        let owner: WorkbenchModel
        let files: FilesRoute?
        let searchOwner: WorkbenchModel
        let search: ChatController?
        let searchSessionID: UUID?
        let searchTitle: String?
    }
    @State private var settingsContext: SettingsContext?
    @State private var openToolsRequest: ChatToolsNavigationRequest?
    @State private var issueValue: WorkflowIssue? { didSet { issueArguments = issueValue?.arguments ?? [:] } }
    @State private var issueArguments: [String: String] = [:]
    private var issue: String? {
        get { issueValue?.reason }
        nonmutating set { issueValue = newValue.map { WorkflowIssue($0, code: "workflow.stepStatus.failed") } }
    }
    @State private var failedAssetRoute: FilesRoute?
    @Environment(\.dLanguageStore) private var language
    private var canvasModel: WorkbenchModel { model.manifest == nil ? automaticQuickModel : model }
    private var installationStates: [String] {
        library.installationStates
    }
    private var quickModelIdentity: String? {
        if quick.category == .text, quick.textPresentation == .chat {
            return chat?.selectedSession?.configuration?.parameters["modelID"]?.string
        }
        return quick.draft?.node.parameters["modelID"]?.string
    }
    private var graphModelIdentities: Set<String> {
        canvasModel.projectSession.openGraphModelIdentities
    }
    @State private var featureHelp = WorkbenchHelpStore()
    @State private var noticesVisible = false
    public init(model: WorkbenchModel, quickModel: WorkbenchModel, quick: QuickGenerationController,
                library: ModelLibraryModel, nodeTags: ModelNodeTagStore, metadata: SharedLibraryStore?, metadataIssue: WorkflowIssue? = nil, settingsRequest: Binding<UUID?> = .constant(nil), windowHasSheet: Bool = false, automaticWorkspace: Bool = true) {
        self._settingsRequest = settingsRequest
        self.windowHasSheet = windowHasSheet
        self.automaticWorkspace = automaticWorkspace
        self.model = model; self.automaticQuickModel = quickModel; self.automaticQuick = quick; self.library = library; self.nodeTags = nodeTags; self.metadata = metadata; self.metadataIssue = metadataIssue
    }
    private func t(_ key: String) -> String { workflowText(language, "refinement.shell." + key) }
    private var canPresentSettings: Bool {
        !noticesVisible && featureHelp.presentation == nil && !windowHasSheet && !settingsVisible && !libraryVisible && !projectsVisible && !languageVisible
            && filesRoute == nil && previewAsset == nil && libraryInfo == nil
            && pendingLibraryDestination == nil && pendingFilesRoute == nil
            && !library.isPresented && !library.isChoosingLocation && !model.hasPendingEditor
            && !quickOwnerIsChanging && !canvasModel.projectSession.isChangingProject
    }
    private func consumeSettingsRequest() {
        guard settingsRequest != nil else { return }
        if settingsVisible { settingsRequest = nil; return }
        guard canPresentSettings else { return }
        settingsRequest = nil
        presentSettings()
    }
    private func presentSettings(section: String = "appearance") {
        guard canPresentSettings else { return }
        let owner = entry == .quick ? quickModel : canvasModel
        let files = owner.manifest.flatMap { manifest in owner.projectSession.currentStore.map {
            FilesRoute(store: $0, instanceID: manifest.effectiveInstanceID, assetID: nil)
        } }
        // Match the owner Quick/Text will actually display, including temporary chat.
        let searchOwner = chatModel
        let target = searchOwner.projectSession.chat
        settingsContext = .init(owner: owner, files: files, searchOwner: searchOwner, search: target,
            searchSessionID: target?.state.selectedSessionID,
            searchTitle: target.map { workspaceDisplayName(searchOwner) + " · " + ($0.selectedSession?.title ?? t("newConversation")) })
        settingsSection = section
        settingsVisible = true
    }
    private func finishSettingsDismissal() { settingsContext = nil }
    private func requestSettingsFiles(_ context: SettingsContext) {
        guard let window = commandScope.window else { return }
        WorkbenchChildPanels.navigate(on: window) {
            guard commandScope.window === window else { return }
            if let route = context.files {
                guard context.owner.projectSession.currentStore === route.store,
                      context.owner.manifest?.effectiveInstanceID == route.instanceID else {
                    issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return
                }
                filesRoute = route
            } else {
                guard context.owner.projectSession.currentStore == nil else { issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return }
                projectsVisible = true
            }
        }
    }

    private func navigate(to destination: Entry) {
        guard destination != entry else { return }
        captureChatReading(); model.beginNavigationIntent()
        model.workbenchEntry = destination
    }
    private func presentQuickModelSelection(expectedIdentity: String? = nil, operation requested: String? = nil, preservingConfiguration: Bool = false) {
        guard !preservingConfiguration || (expectedIdentity != nil && expectedIdentity == quickModelIdentity) else { return }
        let owner = selectionModel.projectSession, temporary = usesTemporaryChat, controller = quick
        let pending = pendingSettingsOperation
        let transfer = pendingPicture
        func route(_ choice: WorkflowModelChoice) -> String? {
            if let pending {
                guard requested == nil || requested == pending,
                      owner.supportsQuick(operationID: pending, identity: choice.id, category: controller.category,
                                          conversation: false) else { return nil }
                return pending
            }
            guard let requested else { return WorkflowModelRoutes.operation(for: choice) }
            guard expectedIdentity == choice.id,
                  let destination = WorkflowRegistry.standard.operation(requested)?.definition.quickCategory,
                  owner.supportsQuick(operationID: requested, identity: choice.id, category: destination,
                    conversation: destination == .text && controller.textPresentation == .chat) else { return nil }
            return requested
        }
        let store = owner.currentStore
        let generation = controller.modelSelectionGeneration, selectedChatID = chat?.state.selectedSessionID
        let selectedDraft = controller.draft
        let selectedIdentity = quickModelIdentity, selectedConfiguration = chat?.selectedSession?.configuration
        let intent = navigationIntent, sourceEntry = entry
        let token = UUID()
        quickSelectionToken = token
        func current() -> Bool {
            quickSelectionToken == token && library.ownsSelection(token) &&
                pendingPicture?.intent == transfer?.intent && (transfer.map(matchesSource) ?? true) &&
                !quickOwnerIsChanging && selectionModel.projectSession === owner && owner.currentStore === store &&
                temporary == usesTemporaryChat && quick === controller &&
                controller.modelSelectionGeneration == generation && controller.draft == selectedDraft &&
                chat?.state.selectedSessionID == selectedChatID && quickModelIdentity == selectedIdentity &&
                chat?.selectedSession?.configuration == selectedConfiguration && navigationIntent == intent && entry == sourceEntry
        }
        library.presentSelection(generation: token, selected: owner.workflowInstallationID(for: quickModelIdentity), identity: expectedIdentity, allowsReselectingCurrent: preservingConfiguration) { id in
            do {
                guard current() else {
                    throw WorkflowIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                }
                var commit: (@MainActor () -> Bool)?
                let choice = try await owner.selectWorkflowInstallation(id: id) { choice in
                    guard current(), expectedIdentity == nil || choice.id == expectedIdentity else {
                        throw WorkflowIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                    }
                    guard let operation = route(choice),
                          !temporary || WorkflowModelRoutes.acceptsOrderedMessages(operation) else { throw WorkflowIssue(library.managementText("noRoute", "此配置没有可用的共享操作。"), code: "modelManagement.noRoute") }
                    if !preservingConfiguration, !temporary {
                        commit = try prepareQuickSelection(controller, operation: operation, identity: choice.id, installation: id)
                    }
                }
                guard current(), owner.workflowInstallationID(for: choice.id) == id else {
                    throw WorkflowIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                }
                guard let operation = route(choice) else { throw WorkflowIssue(library.managementText("noRoute", "此配置没有可用的共享操作。"), code: "modelManagement.noRoute") }
                if !preservingConfiguration { try selectModel(operation: operation, identity: choice.id, prepared: commit); navigate(to: .quick) }
                else if controller.category == .image, pendingPicture != nil { applyPicturePrompt() }
                returnToLibrary = false; library.isPresented = false
                await refreshLibrary(checkModels: false)
            } catch is CancellationError { } catch {
                if library.ownsSelection(token) { library.report(error, context: library.managementText("operationFailed")) }
            }
        }
        let targetName = controller.category == .text && controller.textPresentation == .chat
            ? (chat?.selectedSession.map { $0.title.isEmpty ? workflowText(language, "quick.textWorkspace.newConversation") : $0.title } ?? CommonText.chat.text(language))
            : workflowText(language, "quick.category.\(controller.category.rawValue)")
        let targetTitle = workspaceDisplayName(selectionModel) + " · " + CommonText.quickGeneration.text(language) + " · " + targetName
        library.captureSelectionPresentation(targetTitle, isCurrent: current)
        library.configurationSelectionAction = { item in
            guard library.ownsSelection(token) else { return }
            do {
                guard current(), expectedIdentity == nil || item.identity == expectedIdentity,
                      item.selectable, try owner.modelInventoryConfigurations().contains(item),
                      let prefix = item.identity.split(separator: ":").first,
                      let kind = WorkflowModelKind(rawValue: String(prefix)) else { throw WorkflowIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                let choice = WorkflowModelChoice(id: item.identity, kind: kind, displayName: item.title)
                guard let operation = route(choice) else { throw WorkflowIssue(library.managementText("noRoute", "此配置没有可用的共享操作。"), code: "modelManagement.noRoute") }
                if !preservingConfiguration { try selectModel(operation: operation, identity: choice.id); navigate(to: .quick) }
                else if controller.category == .image, pendingPicture != nil { applyPicturePrompt() }
                returnToLibrary = false; library.isPresented = false
                await refreshLibrary(checkModels: false)
            } catch { library.report(error, context: library.managementText("operationFailed")) }
        }
    }

    private func textWorkspaceMenu(importConversation: WorkbenchGenerationCommand? = nil) -> some View {
        let owner = quick
        let destination = automaticQuickModel.temporaryChatModel ?? quickModel
        let target = destination.projectSession.chat
        let presentation = owner.textPresentation
        let temporary = automaticQuickModel.temporaryChatModel
        let sessionID = target?.state.selectedSessionID
        let current = {
            entry == .quick && quick === owner && owner.category == .text && owner.textPresentation == presentation
                && (automaticQuickModel.temporaryChatModel ?? quickModel) === destination
                && destination.projectSession.chat === target && target?.state.selectedSessionID == sessionID
                && !quickOwnerIsChanging && !temporaryChatChanging && !destination.projectSession.isChangingProject
                && target?.isDiscarding != true
        }
        let unavailable = temporaryChatChanging || quickOwnerIsChanging || destination.projectSession.isChangingProject || target?.isDiscarding == true
        return WorkbenchMenu {
            quickTextWorkspaceRows(presentation: presentation, temporary: temporary != nil,
                language: language, enabled: !unavailable, current: current, importConversation: importConversation,
                temporaryAction: changeTemporaryChat, switchAction: {
                    captureChatReading(); owner.selectTextPresentation(presentation == .chat ? .single : .chat)
                })
        } label: {
            Image(systemName: "ellipsis").frame(width: 28, height: 28)
        }.buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Height.control, panel: false))
            .accessibilityLabel(workflowText(language, "quick.textWorkspace.more"))
            .accessibilityIdentifier("quick-text-internal-menu")
            .help(unavailable ? workflowText(language, "quick.textWorkspace.unavailable") : workflowText(language, "quick.textWorkspace.more"))
            .environment(\.workbenchMenuContext, "text:\(ObjectIdentifier(owner)):\(ObjectIdentifier(destination)):\(presentation):\(sessionID)")
    }
    private var singleTextActions: some View {
        let owner = quick
        // A temporary owner survives a visit to single generation. New conversation
        // must be created in the owner that will actually be visible on return.
        let destination = automaticQuickModel.temporaryChatModel ?? quickModel
        let target = destination.projectSession.chat
        return HStack(spacing: WorkbenchDesign.Space.segmentGap) {
            Button(CommonText.newConversation.text(language), systemImage: "square.and.pencil") {
                guard entry == .quick, quick === owner, owner.category == .text, owner.textPresentation == .single,
                      (automaticQuickModel.temporaryChatModel ?? quickModel) === destination,
                      destination.projectSession.chat === target, let target,
                      !quickOwnerIsChanging, !temporaryChatChanging, !destination.projectSession.isChangingProject,
                      target.isLoaded, !target.isDiscarding, target.saveIssue == nil else { return }
                do {
                    try ChatNewConversation.create(in: target, title: workflowText(language, "quick.textWorkspace.newConversation"), language: language)
                    owner.selectTextPresentation(.chat)
                } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            }.labelStyle(.iconOnly)
                .buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Height.control, panel: false))
                .disabled(target == nil || target?.saveIssue != nil || target?.isLoaded != true || target?.isDiscarding == true || destination.projectSession.isChangingProject || temporaryChatChanging || quickOwnerIsChanging)
                .help(target?.saveIssue.map { ChatErrorText.display($0, code: target?.saveIssueCode, arguments: target?.saveIssueArguments ?? [:], language: language) } ?? (target?.isLoaded != true ? (target?.error.map { ChatErrorText.display($0, code: target?.errorCode, arguments: target?.errorArguments ?? [:], language: language) } ?? workflowText(language, "chat.loading")) : (quickOwnerIsChanging || temporaryChatChanging || destination.projectSession.isChangingProject || target?.isDiscarding == true) ? workflowText(language, "quick.textWorkspace.unavailable") : CommonText.newConversation.text(language)))
                .accessibilityIdentifier("single-text-new-conversation")
            textWorkspaceMenu()
        }
    }

    @State private var chatCanvasTransfer: Task<Void, Never>?
    @State private var recipeNotice: QuickCanvasNotice?
    @State private var nextInsertion: (target: WorkflowCanvasInsertionTarget, point: CGPoint)?
    @State private var savedTicket: UUID?
    private var saveCommand: WorkbenchGenerationCommand {
        let session = model.projectSession
        let title = consistencyText(language, "FLOW-SAVE")
        guard let instance = model.manifest?.effectiveInstanceID, let store = session.currentStore else {
            return .init(title: title, isEnabled: false) {}
        }
        let opening = session.workflowOpeningID, intent = navigationIntent
        let controller = session.workflow
        let enabled = canPresentSettings && controller?.readOnlyReason == nil &&
            controller?.isSaving != true && session.canEditLibraryMetadata
        return .init(title: title, isEnabled: enabled) {
            @MainActor func current() -> Bool {
                model.manifest?.effectiveInstanceID == instance && session.currentStore === store &&
                    session.workflowOpeningID == opening && navigationIntent == intent &&
                    session.canEditLibraryMetadata
            }
            guard enabled, commandScope.permitsCommands, current(), canPresentSettings,
                  session.workflow === controller else { return }
            savedTicket = nil
            Task { @MainActor in
                guard current() else { return }
                // Only explicitly project-owned drafts belong to this save.
                if entry == .quick, displayedOwner === model {
                    do {
                        if quick.category == .text, quick.textPresentation == .chat, let chat {
                            try await chat.flush()
                            guard chat.saveIssue == nil, chat.pendingSaveAttemptID == nil,
                                  chat.pendingAssistanceSaveID == nil, chat.pendingKnowledgeRerankSaveID == nil else { return }
                        } else {
                            let owner = quick
                            try await owner.flush()
                            guard owner.saveIssue == nil, owner.pendingSaveRunID == nil else { return }
                        }
                    } catch {
                        if current() { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
                        return
                    }
                }
                guard current() else { return }
                if controller == nil { await session.openWorkflow() }
                guard current() else { return }
                guard let workflow = session.workflow else { issueValue = session.workflowOpenIssue; return }
                guard (controller == nil || controller === workflow), workflow.services.store === store,
                      workflow.readOnlyReason == nil, !workflow.isSaving else { return }
                await workflow.save()
                guard current(), session.workflow === workflow else { return }
                if workflow.savePresentation == "saved", workflow.progressPresentation?.code == "workflowSaved" {
                    if recipeNotice?.owner == ObjectIdentifier(workflow), recipeNotice?.failure != nil {
                        recipeNotice = nil
                    }
                    savedTicket = UUID()
                } else if let message = workflow.errorMessage {
                    issueValue = WorkflowIssue(message, code: workflow.errorCode ?? "workflow.stepStatus.failed",
                                               arguments: workflow.errorArguments ?? [:])
                }
            }
        }
    }
    @State private var showingRecovery = false
    @State private var recoveryTicket = UUID()
    @State private var recoveryFailure: WorkflowIssue?
    @State private var recoveryInstance: UUID?

    private func projectMenu(width: CGFloat) -> some View {
        let commands = workspaceCommands
        let instance = model.manifest?.effectiveInstanceID
        let url = model.projectURL
        let name = displayedTitle
        let session = model.projectSession
        return WorkbenchMenu(name, keyboardFocusable: true) {
            WorkbenchMenuAction(commands.newProject.title, action: commands.newProject.action).disabled(!commands.newProject.isEnabled)
            WorkbenchMenuAction(commands.openProject.title, action: commands.openProject.action).disabled(!commands.openProject.isEnabled)
            WorkbenchSubmenu(systemMenuText(language, "recent")) {
                WorkbenchMenuForEach(commands.recent.indices, id: \.self) { i in
                    WorkbenchMenuAction(commands.recent[i].title, action: commands.recent[i].action)
                        .disabled(!commands.recent[i].isEnabled)
                }
            }.disabled(commands.recent.isEmpty)
            if let url, let instance {
                WorkbenchMenuDivider()
                WorkbenchMenuAction(workflowText(language, "common.action.showInFinder")) {
                    guard model.manifest?.effectiveInstanceID == instance, model.projectURL == url else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                if width >= 96 {
                    Text(savedTicket == nil || usesTemporaryChat ? name : workflowText(language, "workflow.management.saved"))
                        .lineLimit(1).truncationMode(.middle)
                }
            }.font(.system(size: 13)).foregroundStyle(shellPalette.secondaryColor)
                .padding(.horizontal, 10).frame(maxWidth: width, minHeight: WorkbenchDesign.Height.bar)
                .contentShape(Capsule())
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule)).workbenchPanel(in: Capsule())
            .accessibilityLabel(name).accessibilityIdentifier("workbench-project-menu")
            .help(entry == .quick && instance != nil && !usesTemporaryChat ?
                  workflowText(language, "layout.chip.projectHelp", arguments: ["name": name]) :
                  [name, url?.path].compactMap { $0 }.joined(separator: "\n"))
            .onChange(of: session.lastProject, initial: true) { _, last in
                guard model.manifest == nil, !model.didOfferLastProjectRecovery else { return }
                switch last.state {
                case .offline, .needsAuthorization, .inUse, .replaced, .unreadable:
                    model.didOfferLastProjectRecovery = true
                    let matches = session.recentProjects.filter { $0.name == last.name }
                    recoveryInstance = matches.count == 1 ? matches.first?.effectiveInstanceID : nil
                    showingRecovery = true
                default: break
                }
            }
            .onChange(of: instance) { _, _ in showingRecovery = false; savedTicket = nil }
            .task(id: savedTicket) {
                guard let ticket = savedTicket else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if savedTicket == ticket { savedTicket = nil }
            }
            .popover(isPresented: $showingRecovery, arrowEdge: .top) {
                recoveryHint(session.lastProject, commands: commands)
            }
    }

    private func recoveryHint(_ last: ProjectSession.LastProject, commands: WorkbenchWorkspaceCommands) -> some View {
        let retry = last.state == .inUse || last.state == .offline
        let choose = last.state == .needsAuthorization
        let canRetry = retry && recoveryInstance != nil
        return VStack(alignment: .leading, spacing: 8) {
            Text(workflowText(language, "start.restore.title",
                arguments: ["name": last.name ?? workflowText(language, "workbench.native.recent.last")]))
            if let failure = recoveryFailure {
                Text(workbenchIssueSummary(failure, language: language))
            } else {
                Text(workflowText(language, "start.restore." + String(describing: last.state)))
            }
            Button(workflowText(language, canRetry ? "start.restore.retry" :
                                  (choose ? "start.restore.choose" : "start.restore.open"))) {
                guard model.manifest == nil, model.projectSession.lastProject == last else { showingRecovery = false; return }
                guard canRetry, let id = recoveryInstance,
                      model.projectSession.recentProjects.contains(where: { $0.effectiveInstanceID == id && $0.name == last.name }) else {
                    showingRecovery = false
                    performProjectNavigation { await model.openProject(onFailure: $0) }
                    return
                }
                recoveryTicket = UUID()
                performProjectNavigation { _ in
                    let opened = await model.openRecentProject(id: id.uuidString) { recoveryFailure = $0 }
                    if !opened { recoveryTicket = UUID() }
                    return opened
                }
            }.disabled(!commands.openProject.isEnabled || model.isChangingProject)
                .accessibilityIdentifier("project-recovery-action")
        }.frame(width: 300, alignment: .leading).padding()
            .task(id: recoveryTicket) {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                if !model.isChangingProject { showingRecovery = false }
            }
    }

    private var workspaceCommands: WorkbenchWorkspaceCommands {
        let owner = displayedOwner, instance = displayedOwner.manifest?.effectiveInstanceID
        let store = owner.projectSession.currentStore, epoch = owner.projectSession.navigationEpoch
        let capturedEntry = entry, intent = navigationIntent, originalQuick = quick
        let stopID = originalQuick.activeRunID
        let projectQuick = model.projectSession.projectQuick, targetInstance = model.manifest?.effectiveInstanceID
        let targetName = model.manifest?.name
        func action(_ title: String, enabled: Bool = true, _ perform: @escaping () -> Void) -> WorkbenchGenerationCommand {
            let admitted = enabled && controlsEnabled && !owner.isChangingProject
            return .init(title: title, isEnabled: admitted) {
                guard admitted, commandScope.permitsNavigation else { return }
                WorkbenchChildPanels.navigate(on: commandScope.window) {
                guard canPresentSettings, controlsEnabled,
                      entry == capturedEntry, navigationIntent == intent, displayedOwner === owner,
                      owner.manifest?.effectiveInstanceID == instance, owner.projectSession.currentStore === store,
                      owner.projectSession.navigationEpoch == epoch, !owner.isChangingProject else {
                    issueValue = WorkflowIssue(systemMenuText(language, "stale"), code: "systemMenu.stale"); return
                }
                perform()
                }
            }
        }
        var destinations: [WorkbenchChoiceCommand] = []
        if entry == .quick {
            if let targetName, let projectQuick {
                destinations.append(.init(action(layoutText(language, "currentProject", arguments: ["name": targetName]), enabled: !usesTemporaryChat) {
                    guard model.manifest?.effectiveInstanceID == targetInstance, model.projectSession.projectQuick === projectQuick, quick === originalQuick else { return }
                    captureChatReading(); useProjectQuick = true
                }, selected: quick === projectQuick))
            }
            if automaticWorkspace { destinations.append(.init(action(layoutText(language, "independent"), enabled: !usesTemporaryChat) {
                guard quick === originalQuick else { return }; captureChatReading(); useProjectQuick = false
            }, selected: quick === automaticQuick)) }
            if projectQuick == nil, targetName != nil {
                destinations.append(.init(action(layoutText(language, "enableQuick"), enabled: !usesTemporaryChat) {
                    guard model.manifest?.effectiveInstanceID == targetInstance else { return }
                    captureChatReading()
                    Task { await model.projectSession.enableProjectQuick()
                        if model.manifest?.effectiveInstanceID == targetInstance { useProjectQuick = true; navigate(to: .quick) }
                    }
                }, selected: false))
            }
        }
        return .init(workflow: entry == .workflow, chat: entry == .quick && quick.category == .text && quick.textPresentation == .chat, scope: commandScope,
            save: saveCommand,
            newProject: action(consistencyText(language, "menu.file.new")) { performProjectNavigation { await model.newProject(onFailure: $0) } },
            openProject: action(consistencyText(language, "menu.file.open")) { performProjectNavigation { await model.openProject(onFailure: $0) } },
            recent: model.recentProjects.map { project in action(project.name) { performProjectNavigation { await model.openRecentProject(id: project.id, onFailure: $0) } } },
            files: action(layoutText(language, "projectFiles"), enabled: !usesTemporaryChat && store != nil && instance != nil) {
                if let store, let instance { filesRoute = .init(store: store, instanceID: instance, assetID: nil) }
            }, quickDestination: destinations,
            importAsset: action(systemMenuText(language, "import"), enabled: quickModel.projectSession.currentStore != nil && (entry != .workflow || canvasModel.projectSession.workflow?.canEditCanvas == true)) { beginLibraryImport(forCanvas: capturedEntry == .workflow) },
            library: action(CommonText.library.text(language), enabled: canPresentSettings) {
                expandedContainerNavigation = nil
                openLibrary(nil, forCanvas: capturedEntry == .workflow)
            },
            modes: Entry.allCases.map { mode in .init(action((mode == .quick ? CommonText.quickGeneration : .nodeWorkflow).text(language)) { navigate(to: mode) }, selected: entry == mode) },
            sidebars: [action(systemMenuText(language, sidebarState.leading ? "hideLeft" : "showLeft")) { sidebarState.leading.toggle() },
                       action(systemMenuText(language, sidebarState.trailing ? "hideRight" : "showRight")) { sidebarState.trailing.toggle() }],
            help: action(systemMenuText(language, "guide")) { featureHelp.presentation = .workspace(workflow: entry == .workflow, chat: quick.category == .text && quick.textPresentation == .chat) },
            thirdPartyNotices: action(workflowText(language, "notices.title")) { noticesVisible = true },
            stop: entry == .quick && (quick.category != .text || quick.textPresentation == .single) ? action(CommonText.stopGeneration.text(language), enabled: originalQuick.isRunning && stopID != nil && !originalQuick.isCancelling) {
                if let stopID { originalQuick.requestStop(for: stopID) }
            } : nil,
            retrySave: entry == .quick && (originalQuick.pendingSaveRunID != nil || originalQuick.saveIssue != nil) ? action(CommonText.retrySaving.text(language), enabled: !originalQuick.isRunning) { Task { await originalQuick.retrySave() } } : nil)
    }
    private func performProjectNavigation(_ operation: @escaping @MainActor (@escaping (WorkflowIssue) -> Void) async -> Bool) {
        guard let window = commandScope.window, let sourceView = commandScope.sourceView else { return }
        let owner = model, sourceEntry = entry
        let intent = model.beginNavigationIntent()
        Task {
            var failure: WorkflowIssue?
            let opened = await operation { failure = $0 }
            // A user navigation supersedes this UI response. Merely switching
            // applications does not: retain the owned error without activating D.
            guard model === owner,
                  navigationIntent == intent, entry == sourceEntry,
                  commandScope.window === window, commandScope.sourceView === sourceView,
                  !sourceView.isHiddenOrHasHiddenAncestor else { return }
            if opened { navigate(to: .workflow) }
            else if let failure { issueValue = failure }
        }
    }
    @State private var navigationSource = WorkflowNavigationSource()
    private let navigationModeWidth: CGFloat = WorkbenchDesign.Shell.modeGroupWidth
    private let navigationTop = WorkbenchDesign.Shell.stripTop
    @State private var windowControlSize = CGSize(width: 80, height: 32)
    @Environment(\.accessibilityReduceMotion) private var reduceShellMotion
    @Environment(\.colorScheme) private var shellScheme
    private var shellPalette: WorkbenchPalette {
        automaticQuickModel.chatDisplaySettings.preferences.resolvedAppearance.palette(for: shellScheme)
    }
    @State private var assetNavigationTarget = WorkflowAssetDragButton.Target()

    private var modeSwitcher: some View {
        WorkbenchGlassSegments(title: consistencyText(language, "APP-MODE"),
            selection: Binding(get: { entry }, set: { navigate(to: $0) }),
            choices: Entry.allCases.map { ($0, ($0 == .quick ? CommonText.quickGeneration : .nodeWorkflow).text(language)) },
            identifiers: Entry.allCases.map { "workbench-entry-" + $0.rawValue },
            trackThickness: WorkbenchDesign.Height.control,
            symbols: Entry.allCases.map { $0 == .quick ? "bolt" : "flowchart" }, alwaysIcons: true)
            .background(alignment: .leading) {
                WorkflowAssetDragButton(target: assetNavigationTarget)
                    .frame(width: WorkbenchDesign.Height.control).accessibilityHidden(true)
            }
            .accessibilityIdentifier("workbench-entry")
            .workbenchHelp("APP-MODE")
    }
    private func globalButton(_ id: String, symbol: String, action: @escaping () -> Void) -> some View {
        let title = workflowText(language, "shell.global." + id + "Help")
        return Button {
            guard commandScope.permitsCommands, controlsEnabled, canPresentSettings else { return }
            action()
        } label: { Image(systemName: symbol).frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control) }
        .buttonStyle(WorkbenchIconButtonStyle()).help(title).accessibilityLabel(title)
        .accessibilityIdentifier("workbench-global-" + id)
    }

    @ViewBuilder private var localFeedback: some View {
        if let issue {
            HStack {
                WorkbenchIssueText(raw: issue, key: issueValue?.code, arguments: issueArguments)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let failedAssetRoute {
                    Button(baselineText(language, "files.inspect")) {
                        self.issue = nil; self.failedAssetRoute = nil
                        if libraryVisible { returnToLibrary = true; pendingFilesRoute = failedAssetRoute; libraryVisible = false }
                        else { filesRoute = failedAssetRoute }
                    }
                }
                Button(baselineText(language, "label.ok")) { self.issue = nil; failedAssetRoute = nil }
            }.padding(10).workbenchPanel(cornerRadius: 12)
        }
    }

    @ViewBuilder private var cleanupFeedback: some View {
        if automaticQuickModel.temporaryCleanupPending {
            HStack {
                Text(workflowText(language, "chat.temporary.cleanupPending"))
                Spacer()
                Button(workflowText(language, "workbench.startup.retry")) {
                    automaticQuickModel.temporaryCleanupPending = false
                    Task { @MainActor in await automaticQuickModel.retryTemporaryCleanup() }
                }
                Button(baselineText(language, "label.ok")) { automaticQuickModel.temporaryCleanupPending = false }
            }.padding(10).workbenchPanel(cornerRadius: 12)
        }
    }

    @State private var displayWidth = NSScreen.main?.visibleFrame.width ?? WorkbenchSidebarLayout.minimumWindowWidth
    @ViewBuilder private var workspaceContent: some View {
        #if DEBUG
        let _ = WorkbenchCategoryUpdateProbe.workbenchBody?()
        #endif
        VStack(spacing: 0) {
            ZStack {
                RetainedContentHost(content: Group {
                        if quick.category == .text, let chat {
                            VStack(spacing: 0) {
                                if quick.textPresentation == .chat {
                                    ChatWorkbenchView(chat: chat, model: chatModel,
                                        onChooseModel: { openModelChoices(.text) },
                                        onImagePrompt: showPicturePrompt,
                                        onRecoverModel: { presentQuickModelSelection(expectedIdentity: quickModelIdentity, preservingConfiguration: true) },
                                        onOpenLibrary: { openLibrary(.assets, forCanvas: false) },
                                        onImportAsset: { beginLibraryImport(forCanvas: false) },
                    importTargetTitle: quickImportTitle,
                                        openToolsRequest: openToolsRequest,
                                        onToolsOpened: { id in if openToolsRequest?.id == id { openToolsRequest = nil } },
                                        onSavedAsset: { [intent = navigationIntent, project = canvasModel.projectSession.currentStore] reference in
                                            let session = chat.state.selectedSessionID
                                            Task {
                                                guard chat.state.selectedSessionID == session, navigationIntent == intent,
                                                      self.chat === chat, canvasModel.projectSession.currentStore === project else { return }
                                                do {
                                                    if chat.isTemporary, let destination = automaticQuickModel.projectSession.currentStore {
                                                        let saved = try await chat.retainTemporaryText(reference, in: destination)
                                                        guard chat.state.selectedSessionID == session, navigationIntent == intent,
                                                              self.chat === chat, canvasModel.projectSession.currentStore === project else { return }
                                                        await resultToCanvas(saved, from: destination)
                                                    } else { await resultToCanvas(reference, from: chat.store) }
                                                } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
                                            }
                                        },
                                        onRetainTemporary: { [intent = navigationIntent, project = canvasModel.projectSession.currentStore] reference, useInWorkflow, activity in
                                            let session = chat.state.selectedSessionID
                                            guard let destination = automaticQuickModel.projectSession.currentStore else { throw WorkflowIssue("长期工作区不可用。", code: "consistency.ownedIssue.e0") }
                                            let saved = try await chat.retainTemporaryText(reference, in: destination, admittedActivity: activity)
                                            await refreshLibrary(checkModels: false)
                                            try Task.checkCancellation()
                                            if useInWorkflow, navigationIntent == intent, chat.state.selectedSessionID == session,
                                               self.chat === chat, canvasModel.projectSession.currentStore === project {
                                                await resultToCanvas(saved, from: destination)
                                            }
                                        },
                                        onAssetsChanged: { Task { await refreshLibrary(checkModels: false) } },
                                        onSavedValue: { value, activity in
                                            try Task.checkCancellation()
                                            if chat.isTemporary {
                                                guard let destination = automaticQuickModel.projectSession.currentStore,
                                                      case .record(let schema, var fields) = value,
                                                      case .asset(let source)? = fields["source"] else { throw WorkflowIssue("字段来源不可用。", code: "consistency.ownedIssue.e1") }
                                                fields["source"] = .asset(try await chat.retainTemporaryText(source, in: destination, admittedActivity: activity))
                                                try Task.checkCancellation()
                                                await valueToCanvas(.record(schema: schema, fields: fields), from: destination)
                                            } else if case .asset(let saved) = value {
                                                await resultToCanvas(saved, from: chat.store)
                                            } else { await valueToCanvas(value, from: chat.store) }
                                        },
                                        onResolveSharedAsset: { projectID, instanceID in
                                            try await store(for: projectID, instanceID: instanceID)
                                        }, textWorkspaceActions: { AnyView(textWorkspaceMenu(importConversation: $0)) })
                                        .environment(\.workflowModelPreparation, library.nodePreparationPresentation)
                                        .environment(\.workflowModelInstallations, quickModelIdentity.flatMap { identity in
                                            selectionModel.projectSession.workflowInstallationID(for: identity).map { [identity: $0] }
                                        } ?? [:])
                                        .id(chat.store.rootURL.standardizedFileURL.path)
                                        .disabled(quickOwnerIsChanging || chat.isDiscarding || chatModel.projectSession.isChangingProject)
                                    QuickBackgroundStatus(quick: quick)
                                } else { quickSurface }
                            }
                        } else { quickSurface }
                }.workbenchTheme(paintsCanvas: false).environment(\.dLanguageStore, language)
                    .preferredColorScheme(automaticQuickModel.chatDisplaySettings.resolvedColorScheme)
                    .environment(\.chatDisplayPreferences, automaticQuickModel.chatDisplaySettings.preferences),
                    visible: entry == .quick, identifier: "quick-retained-surface",
                    fallbackSize: CGSize(width: 760, height: 500), inheritsWindowSafeArea: false, preservesHiddenSize: true)
                    .transaction { $0.animation = nil }
                    .accessibilityHidden(entry != .quick)
                RetainedContentHost(content: WorkflowHostView(model: canvasModel, nodeTags: nodeTags, metadata: metadata, library: library, onQuickUse: useNode,
                    libraryContent: canvasLibraryContent,
                    libraryHeaderContent: { mode in AnyView(libraryBrowser(compact: true, at: { nil }, canvasMode: mode, forCanvas: true, headerOnly: true)) },
                    onExpandLibrary: { mode, context, clear, navigation in
                        expandedContainerNavigation = navigation
                        openLibrary(mode, forCanvas: true, context: context, clearContext: clear)
                    },
                    onImportLibraryAsset: { beginLibraryImport(forCanvas: true) },
                    onSharedAssetDrop: acceptSharedAssetDrop,
                    acceptsLegacyAsset: { projectID, assetID in
                        guard let instance = SharedLibraryProjection.resolvedInstanceID(projectID: projectID,
                            instanceID: nil, projects: projects) else { return false }
                        return canvasModel.projectSession.workflow?.projectInstanceID == instance &&
                            projects.contains(where: { $0.effectiveInstanceID == instance && $0.assets.contains(where: { $0.id == assetID }) })
                    }).environment(\.workbenchNavigationSource, navigationSource)
                    .environment(\.quickCanvasNotice, recipeNotice)
                    .workbenchTheme(paintsCanvas: false).environment(\.dLanguageStore, language)
                    .preferredColorScheme(automaticQuickModel.chatDisplaySettings.resolvedColorScheme)
                    .environment(\.chatDisplayPreferences, automaticQuickModel.chatDisplaySettings.preferences),
                    visible: entry == .workflow, identifier: "workflow-retained-surface",
                    fallbackSize: CGSize(width: 760, height: 500), inheritsWindowSafeArea: false)
                    .transaction { $0.animation = nil }
                    .accessibilityHidden(entry != .workflow)
            }

        }
        .frame(minWidth: min(displayWidth, WorkbenchSidebarLayout.minimumWindowWidth), minHeight: 580)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { note in
            if let window = note.object as? NSWindow, window.isMainWindow,
               let width = window.screen?.visibleFrame.width { displayWidth = width }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            if let screen = NSApp.mainWindow?.screen { displayWidth = screen.visibleFrame.width }
        }
        .overlay(alignment: .bottom) {
            VStack {
                if !libraryVisible { localFeedback }
                cleanupFeedback
            }.padding(.horizontal, 12).padding(.bottom, 8)
        }

        #if DEBUG
        .onAppear { testNavigationObserver?(navigate(to:)) }
        #endif
        .environment(\.workbenchNavigationTop, navigationTop)
        .environment(\.workbenchNavigationModeWidth, navigationModeWidth)
        .overlay(alignment: .top) {
            WorkbenchWindowDragRegion()
                .frame(height: navigationTop + WorkbenchDesign.Height.bar)
                .onDrop(of: WorkflowPanelDropRefusal.toolbarTypes(canvasActive: entry == .workflow),
                        delegate: WorkflowPanelDropRefusal())
        }
        .overlay(alignment: .top) {
            let dragOwner = quick
            let dragStore = quickModel.projectSession.currentStore
            WorkbenchNavigationShell { modeSwitcher } context: {
                ZStack {
                    WorkbenchCategoryPicker(selection: quick.category, owner: ObjectIdentifier(quick), enabled: entry == .quick && !quickOwnerIsChanging) { category in
                        guard entry == .quick, quick === dragOwner, quickModel.projectSession.currentStore === dragStore else { return }
                        selectCategory(category)
                    }.workbenchHelp("QUICK-MODALITY")
                        .environment(\.workbenchContentVisible, entry == .quick)
                        .opacity(entry == .quick ? 1 : 0).allowsHitTesting(entry == .quick).accessibilityHidden(entry != .quick)
                    WorkbenchWindowWorkflowNavigation(controller: canvasModel.projectSession.workflow,
                        source: navigationSource, scope: commandScope, active: entry == .workflow)
                        .opacity(entry == .workflow ? 1 : 0).allowsHitTesting(entry == .workflow).accessibilityHidden(entry != .workflow)
                }.animation(reduceShellMotion || automaticQuickModel.chatDisplaySettings.preferences.resolvedAppearance.motion == 0 ? nil : WorkbenchDesign.Motion.fade, value: entry)
            }.padding(.top, navigationTop)
        }
        .environment(\.workbenchWindowControlSize, windowFullScreen ? CGSize(width: 80, height: 32) : windowControlSize)
        .overlay(alignment: .topLeading) {
            WorkbenchNativeWindowControls(fullScreen: $windowFullScreen, size: $windowControlSize)
                .padding(.leading, WorkbenchDesign.Space.contentInset).padding(.top, max(0, WorkbenchDesign.Shell.trafficLightCenterY - windowControlSize.height / 2))
        }
        .overlay(alignment: .topLeading) {
            GeometryReader { proxy in
                let x = WorkbenchDesign.Space.contentInset + (windowFullScreen ? 0 : windowControlSize.width + 12)
                let space = (proxy.size.width - WorkbenchDesign.Shell.navWidth) / 2 - x - 12
                projectMenu(width: max(WorkbenchDesign.Height.bar, min(220, space)))
                    .padding(.leading, x).padding(.top, navigationTop)
            }
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: WorkbenchDesign.Space.block) {
                if entry == .quick, let identity = quickModelIdentity, quickModel.projectSession.explicitModelChecking.contains(identity) {
                    ProgressView().controlSize(.small).help(t("checkingModel"))
                } else if entry == .workflow, !canvasModel.projectSession.explicitModelChecking.isDisjoint(with: graphModelIdentities) {
                    ProgressView().controlSize(.small).help(t("checkingWorkflow"))
                }
                HStack(spacing: WorkbenchDesign.Space.segmentGap) {
                    globalButton("library", symbol: "books.vertical") {
                        expandedContainerNavigation = nil
                        openLibrary(nil, forCanvas: entry == .workflow)
                    }
                    globalButton("models", symbol: "cube") { library.presentManagement() }
                    globalButton("settings", symbol: "gearshape") { presentSettings() }
                }.padding(WorkbenchDesign.Space.compactInset).workbenchPanel(in: Capsule()).disabled(!canPresentSettings)
                    .accessibilityElement(children: .contain).accessibilityIdentifier("workbench-global")
            }.padding(.top, navigationTop).padding(.trailing, WorkbenchDesign.Space.block)
        }
    }
    private var menuContext: String {
        let instance = canvasModel.manifest?.effectiveInstanceID.uuidString ?? "none"
        return "workbench:\(entry.rawValue):\(ObjectIdentifier(quick)):\(instance)"
    }
    private var workspacePanels: some View {
        workspaceContent
        .background(WorkbenchCommandWindow(scope: commandScope))
        .focusedSceneValue(\.workbenchWorkspace, workspaceCommands)
        .focusedSceneValue(\.workbenchSave, canPresentSettings ? saveCommand : nil)
        .environment(\.workbenchSaveAction, canPresentSettings ? saveCommand : nil)
        .environment(\.workbenchHelpStore, featureHelp)
        .workbenchSheet(item: $featureHelp.presentation, title: workflowText(language, "childPanel.name.help"), size: .read) { presentation in
            WorkbenchFeatureGuide(presentation: presentation, store: featureHelp)
                .environment(\.dLanguageStore, language)
        }
        .workbenchNoticesSheet(isPresented: $noticesVisible, language: language)
        .environment(\.workbenchSidebars, sidebarState)
        .environment(\.workbenchMenuContext, menuContext)
        .environment(\.openWorkbenchSettings, { section in presentSettings(section: section) })
        .workbenchTheme(paintsCanvas: false)
        .ignoresSafeArea(.container, edges: windowFullScreen ? [] : .top)
        .modifier(WorkbenchCanvasModifier(state: automaticQuickModel.chatDisplaySettings, stylesWindowTitlebar: true))
        .environment(\.chatDisplayPreferences, automaticQuickModel.chatDisplaySettings.preferences)
        .preferredColorScheme(automaticQuickModel.chatDisplaySettings.resolvedColorScheme)
        .onAppear { consumeSettingsRequest() }
        .onChange(of: canvasModel.manifest?.effectiveInstanceID, initial: true) { _, owner in changeLibraryNavigationOwner(owner) }
        .onChange(of: settingsRequest) { _, _ in consumeSettingsRequest() }
        .onChange(of: canPresentSettings) { _, ready in if ready { consumeSettingsRequest() } }
        .workbenchSheet(isPresented: $settingsVisible, title: workflowText(language, "childPanel.name.settings"), size: .settings, onDismiss: finishSettingsDismissal) {
            if let language, let context = settingsContext {
                WorkbenchSettingsView(model: context.owner, library: library, language: language,
                    projectPath: context.files?.store.rootURL.path, searchTargetLabel: context.searchTitle,
                    onProjectFiles: { requestSettingsFiles(context) },
                    onSearchSettings: nil, chat: context.search, initialSection: settingsSection,
                    isChatContextValid: {
                        guard let target = context.search else { return false }
                        return context.searchOwner.projectSession.chat === target
                            && context.searchOwner.projectSession.currentStore === target.store
                            && target.state.selectedSessionID == context.searchSessionID
                            && !context.searchOwner.projectSession.isChangingProject
                    }).workbenchPresentation(state: context.owner.chatDisplaySettings)
            }
        }
        .onChange(of: libraryVisible) { _, shown in
            if !shown { nextInsertion = nil }
            if shown {
                let transfer = modelPickerCategory == .image && pendingPicture?.intent == navigationIntent
                let next = model.beginNavigationIntent()
                if transfer { pendingPicture?.intent = next }
            } else if pendingLibraryDestination == nil && !library.isPresented {
                pendingPicture = nil
            }
        }
        .workbenchSheet(isPresented: $libraryVisible, title: modelPickerCategory.map { pickerTitle($0) } ?? CommonText.library.text(language),
            size: .browse, positionID: modelPickerCategory == nil ? "library" : "picker", onDismiss: finishLibraryDismissal) {
            VStack(spacing: 0) {
                localFeedback
                if !libraryOwner(forCanvas: expandedLibraryForCanvas).projectSession.explicitModelChecking.isEmpty {
                    Text(t("checkingModel"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).padding(.vertical, 5)
                }
                if let context = expandedLibraryContext, let controller = canvasModel.projectSession.workflow {
                    HStack {
                        Text(context.displayName(in: controller, language: language))
                        Button { expandedLibraryContext = nil; clearExpandedContext() } label: { Image(systemName: "xmark.circle") }
                            .help(workspaceText(language, "removeRelated"))
                    }.padding(.horizontal, 12).padding(.vertical, 8)
                }
                libraryBrowser(compact: false, at: {
                    guard let nextInsertion else { return CGPoint(x: 160, y: 140) }
                    guard canvasModel.projectSession.workflow?.isCurrent(nextInsertion.target) == true else { return nil }
                    return nextInsertion.point
                }, canvasMode: expandedLibraryMode, forCanvas: expandedLibraryForCanvas)
                    .environment(\.workflowLibraryContext, expandedLibraryContext)
                    .environment(\.workflowContainerNavigation, expandedLibraryNavigation)
                if modelPickerCategory != nil, !expandedLibraryForCanvas {
                    let picker = pickerState, intent = navigationIntent
                    ExistingModelButton(model: library, picker: true) {
                        focusAddedResource($0, picker: picker, intent: intent)
                    }.padding(8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task { await refreshLibrary(checkModels: true) }
            .workbenchPresentation(state: automaticQuickModel.chatDisplaySettings)
        }
        .workbenchSheet(isPresented: $projectsVisible, title: workflowText(language, "childPanel.name.projects"), size: .browse) {
            VStack(spacing: 0) {
                ProjectChooserView(recentProjects: model.recentProjects, isBusy: model.isChangingProject,
                    onNew: { Task { if await model.newProject() { projectsVisible = false; navigate(to: .workflow) } } },
                    onOpen: { Task { if await model.openProject() { projectsVisible = false; navigate(to: .workflow) } } },
                    onRecent: { id in Task { if await model.openRecentProject(id: id) { projectsVisible = false; navigate(to: .workflow) } } },
                    onModels: { presentQuickModelSelection() })
                if let error = model.errorMessage {
                    WorkbenchIssueText(raw: error, key: model.projectSession.errorCode, arguments: model.projectSession.errorArguments).foregroundStyle(.red).padding()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .workbenchPresentation(state: automaticQuickModel.chatDisplaySettings)
        }
        .workbenchSheet(item: $filesRoute, title: workflowText(language, "childPanel.name.files"), size: .browse) { route in
            ProjectFilesView(store: route.store, instanceID: route.instanceID,
                isActive: { (canvasModel.projectSession.currentStore === route.store &&
                    canvasModel.manifest?.effectiveInstanceID == route.instanceID) ||
                    (automaticQuickModel.projectSession.currentStore === route.store &&
                     automaticQuickModel.manifest?.effectiveInstanceID == route.instanceID) },
                modelLibrary: library.library,
                onContentsChanged: { changedStore, instanceID, refreshMedia in
                    let primary = model.projectSession
                    let quickOwner = automaticQuickModel.projectSession
                    if primary.currentStore === changedStore {
                        await primary.refreshAfterFileOperation(store: changedStore, instanceID: instanceID,
                            refreshMedia: refreshMedia)
                    }
                    if quickOwner !== primary, quickOwner.currentStore === changedStore {
                        await quickOwner.refreshAfterFileOperation(store: changedStore, instanceID: instanceID,
                            refreshMedia: refreshMedia)
                    }
                    guard (primary.currentStore === changedStore && primary.manifest?.effectiveInstanceID == instanceID) ||
                          (quickOwner.currentStore === changedStore && quickOwner.manifest?.effectiveInstanceID == instanceID) else { return }
                    await refreshLibrary(checkModels: false)
                },
                saveDraftsForBackup: { captured, instanceID in
                    guard captured === route.store, instanceID == route.instanceID else {
                        throw WorkflowIssue("项目已切换；备份未创建。", code: "consistency.ownedIssue.e3")
                    }
                    let primary = model.projectSession
                    let quickOwner = automaticQuickModel.projectSession
                    let primaryMatches = primary.currentStore === captured && primary.manifest?.effectiveInstanceID == instanceID
                    let quickMatches = quickOwner.currentStore === captured && quickOwner.manifest?.effectiveInstanceID == instanceID
                    guard primaryMatches || quickMatches else { throw WorkflowIssue("项目已切换；备份未创建。", code: "consistency.ownedIssue.e3") }
                    if primaryMatches { try await primary.saveWorkflowForBackup(store: captured, instanceID: instanceID) }
                    if quickOwner !== primary && quickMatches {
                        try await quickOwner.saveWorkflowForBackup(store: captured, instanceID: instanceID)
                    }
                    try Task.checkCancellation()
                    guard (primary.currentStore === captured && primary.manifest?.effectiveInstanceID == instanceID) ||
                          (quickOwner.currentStore === captured && quickOwner.manifest?.effectiveInstanceID == instanceID) else {
                        throw WorkflowIssue("项目已切换；备份未创建。", code: "consistency.ownedIssue.e3")
                    }
                    if automaticQuick.store === captured && automaticQuick.isLoaded { try await automaticQuick.flush() }
                    try Task.checkCancellation()
                    guard (primary.currentStore === captured && primary.manifest?.effectiveInstanceID == instanceID) ||
                          (quickOwner.currentStore === captured && quickOwner.manifest?.effectiveInstanceID == instanceID) else {
                        throw WorkflowIssue("项目已切换；备份未创建。", code: "consistency.ownedIssue.e3")
                    }
                },
                onOpenRestored: { url in
                    await model.openProject(at: url)
                    if model.projectSession.currentStore?.rootURL.standardizedFileURL == url.standardizedFileURL {
                        filesRoute = nil; useProjectQuick = true
                        navigate(to: model.projectSession.projectQuick == nil ? .workflow : .quick)
                        await refreshLibrary(checkModels: false)
                        return nil
                    }
                    return WorkflowIssue(model.errorMessage ?? "Restored project could not be opened.",
                        code: model.projectSession.errorCode ?? "files.error.restoredOpen", arguments: model.projectSession.errorArguments)
                }, onOpenGraph: { graphID, nodeID in
                    guard ((model.projectSession.currentStore === route.store &&
                            model.manifest?.effectiveInstanceID == route.instanceID) ||
                           (automaticQuickModel.projectSession.currentStore === route.store &&
                            automaticQuickModel.manifest?.effectiveInstanceID == route.instanceID)),
                          let controller = canvasModel.projectSession.workflow,
                          controller.projectInstanceID == route.instanceID,
                          controller.graphs.contains(where: { $0.id == graphID && $0.nodes.contains(where: { $0.id == nodeID }) }) else { return false }
                    controller.selectedGraphID = graphID; controller.selectedNodeID = nodeID
                    returnToLibrary = false; filesRoute = nil; navigate(to: .workflow)
                    return true
                }, onClose: { filesRoute = nil }, initialAssetID: route.assetID, modelPresentation: library)
            .workbenchPresentation(state: automaticQuickModel.chatDisplaySettings)
        }
    }
    private var presentedWorkspace: some View {
        workspacePanels
        .workbenchSheet(isPresented: Binding(get: { library.isPresented }, set: { library.isPresented = $0 }), title: workflowText(language, library.workspace == "downloads" ? "modelManagement.downloadTitle" : "modelManagement.modelTitle"), size: .browse, positionID: library.workspace == "downloads" ? "downloads" : "models", onDismiss: restoreLibraryIfNeeded) {
            ModelLibraryView(model: library)
                .startModelPicker(returnAfterDownload: returnToLibrary && modelPickerCategory != nil,
                                  didChooseTarget: { returnToLibrary = false },
                                  recommend: entry == .quick && library.selectionAction == nil ? {
                    openModelChoices(quick.category)
                    libraryVisible = false
                    returnToLibrary = true
                    library.isPresented = false
                } : nil)
            .workbenchPresentation(state: automaticQuickModel.chatDisplaySettings)
        }

        .workbenchSheet(isPresented: $languageVisible, title: workflowText(language, "childPanel.name.language"), size: .form) {
            VStack {
                if let language { LanguageSettingsView(store: language) }
                HStack {
                    Spacer()
                    Button(workspaceText(language, "cancel"), role: .cancel) { languageVisible = false }.keyboardShortcut(.cancelAction)
                }
            }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            .workbenchPresentation(state: automaticQuickModel.chatDisplaySettings)
        }
        .task {
            if quick.state.drafts.isEmpty && quick.state.navigation == nil { quick.select(operationID: "d.model.language", modelID: "") }
            await refreshLibrary(checkModels: false)
            #if DEBUG
            WorkbenchCategoryUpdateProbe.phase("initial-library-ready")
            #endif
        }
        .workbenchSheet(isPresented: Binding(get: { pictureConfirmation != nil },
            set: { if !$0 { pictureConfirmation = nil } }), title: workflowText(language, "chat.transfer.imageTitle"),
            size: .form) {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: Binding(get: { pictureConfirmation?.text ?? "" },
                    set: { pictureConfirmation?.text = $0 }))
                    .frame(minHeight: 70, idealHeight: max(70, PicturePrompt.height(pictureConfirmation?.text ?? "") - 206))
                    .font(.body).accessibilityIdentifier("chat-transfer-editor")
                    .accessibilityLabel(workflowText(language, "chat.transfer.imageTitle"))
                Text(workflowText(language, "chat.transfer.trim"))
                Text(workflowText(language, pictureConfirmation?.temporary == true
                    ? "chat.transfer.persist" : "chat.transfer.draft")).foregroundStyle(.workbenchDetail)
                HStack {
                    Spacer()
                    Button(workspaceText(language, "cancel"), role: .cancel) { pictureConfirmation = nil }
                    Button(workflowText(language, "chat.transfer.take")) {
                        guard let request = pictureConfirmation,
                              !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        pictureConfirmation = nil
                        beginPictureTransfer(request)
                    }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(pictureConfirmation?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                        .accessibilityIdentifier("chat-transfer-confirm")
                }
            }.workbenchSheetTextPadding()
        }
        .onDisappear { chatCanvasTransfer?.cancel() }
        .onChange(of: chat?.state.selectedSessionID) { chatCanvasTransfer?.cancel() }
        .onChange(of: canvasModel.projectSession.currentStore.map(ObjectIdentifier.init)) { chatCanvasTransfer?.cancel() }
        .onChange(of: quick.textPresentation) { chatCanvasTransfer?.cancel() }
        .onChange(of: navigationIntent) { _, current in
            chatCanvasTransfer?.cancel()
            if pendingPicture?.intent != current { pendingPicture = nil }
            pictureConfirmation = nil
        }
        .onChange(of: canvasModel.projectSession.workflow?.graph?.id) { _, id in
            if !QuickCanvasNotice.remains(recipeNotice, graph: id, onCanvas: entry == .workflow) { recipeNotice = nil }
        }
        .onChange(of: entry) { _, mode in if !QuickCanvasNotice.remains(recipeNotice, graph: canvasModel.projectSession.workflow?.graph?.id, onCanvas: mode == .workflow) { recipeNotice = nil }; pictureCheck = nil; pendingPicture = nil; pictureConfirmation = nil; pictureVisit = nil }
        .onChange(of: ObjectIdentifier(quick)) { _, _ in pictureCheck = nil; pendingPicture = nil; pictureConfirmation = nil; pictureVisit = nil }
        .onChange(of: quick.category) { _, category in
            chatCanvasTransfer?.cancel()
            pictureConfirmation = nil
            if category != .image { pendingPicture = nil; pictureCheck = nil; pictureVisit = nil }
        }
        .task(id: selectionOpportunity) { await chooseOnlyInstalledModel() }
        // Draft autosaves do not change installed models or assets. Refresh at
        // result/publication boundaries, not on every typing pause.
        .onChange(of: quick.isRunning) { _, running in
            if running, quick.category == .image { pictureSubmitted = true }
            if !running { Task { await refreshLibrary(checkModels: false) } }
        }
        .onChange(of: quick.pendingSaveRunID) { _, _ in Task { await refreshLibrary(checkModels: false) } }
        .onChange(of: library.isPresented) { _, presented in
            if !presented {
                quickSelectionToken = UUID()
                pendingPicture = nil
                Task { await refreshLibrary(checkModels: false) }
            }
        }
        .onChange(of: installationStates) { _, _ in Task { await refreshLibrary(checkModels: false) } }
        .onChange(of: model.manifest?.effectiveInstanceID) { _, _ in
            useProjectQuick = true; model.viewers.reconcile()
            Task { await refreshLibrary(checkModels: false) }
        }
        .onChange(of: automaticQuickModel.manifest?.effectiveInstanceID) { _,_ in automaticQuickModel.viewers.reconcile() }
        .workbenchConfirmation(workspaceText(language, "pinLegacy"),isPresented:Binding(get:{pendingLegacyPreview != nil},set:{if !$0 {pendingLegacyPreview=nil}})) {
            if let value=pendingLegacyPreview {
                Button(workspaceText(language, "pinAndView")) {
                    pendingLegacyPreview=nil;Task { await previewLibraryEntry(value,allowPin:true) }
                }.keyboardShortcut(.defaultAction)
            }
            Button(workspaceText(language, "cancel"),role:.cancel) { pendingLegacyPreview=nil }.keyboardShortcut(.cancelAction)
        } message: { Text(workspaceText(language, "pinExplanation")) }
        .onChange(of: model.manifest?.revision) { _, _ in Task { await refreshLibrary(checkModels: false) } }


    }
    public var body: some View {
        presentedWorkspace
        .disclosureGroupStyle(WorkbenchDisclosureStyle())
        .workbenchSheet(item: $previewAsset, title: workflowText(language, "childPanel.name.preview"), size: .media, onDismiss: {
            if let pendingFilesRoute {
                returnToLibrary = false; filesRoute = pendingFilesRoute; self.pendingFilesRoute = nil
            }
            else { restoreLibraryIfNeeded() }
        }) { value in
            VStack {
                QuickAssetPreview(store: value.store, reference: value.reference, compact: false)
                if let target = value.chatTarget, let sessionID = value.chatSessionID, let choice = value.chatChoice {
                    ChatLibraryAttachmentButton(chat: target, sessionID: sessionID, source: value.store, choice: choice,
                        isCurrent: { chat === target && target.state.selectedSessionID == sessionID && !quickOwnerIsChanging },
                        wording: { en, zh in language?.effectiveLanguageIdentifier.hasPrefix("zh") == true ? zh : en },
                        onAdopted: { returnToLibrary = false; previewAsset = nil; Task { await refreshLibrary(checkModels: false) } })
                }
                Button(baselineText(language, "files.inspect", fallback: "查看文件位置")) {
                    Task {
                        let snapshot = await value.store.snapshot()
                        pendingFilesRoute = .init(store: value.store, instanceID: snapshot.effectiveInstanceID,
                            assetID: value.reference.assetID)
                        previewAsset = nil
                    }
                }
            }.workbenchSheetTextPadding()
            .workbenchPresentation(state: automaticQuickModel.chatDisplaySettings)
        }
        .workbenchSheet(item: $libraryInfo, title: libraryInfo?.item.title ?? CommonText.library.text(language), size: .read, onDismiss: restoreLibraryIfNeeded) { value in
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.contentInset) {
                    Text(value.item.detail)
                    ForEach(value.facts, id: \.self) { Text($0).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .workbenchPresentation(state: automaticQuickModel.chatDisplaySettings)
        }
        .environment(\.metadataEditorLifecycle, MetadataEditorLifecycle(begin: model.beginEditing, end: model.endEditing))
        .focusedSceneValue(\.workbenchGeneration, WorkbenchGenerationCommand(title: systemMenuText(language, "generate"), isEnabled: quickCommandEnabled,
            action: { if commandScope.permitsCommands && quickCommandEnabled { quick.start() } }))
    }
    private func presentLibraryDestination(_ value: LibraryDestination) {
        if libraryVisible {
            returnToLibrary = true; pendingLibraryDestination = value; libraryVisible = false
        } else { openLibraryDestination(value) }
    }
    private func finishLibraryDismissal() {
        if let pendingFilesRoute {
            self.pendingFilesRoute = nil; returnToLibrary = false; filesRoute = pendingFilesRoute
            return
        }
        guard let pending = pendingLibraryDestination else { return }
        pendingLibraryDestination = nil; openLibraryDestination(pending)
    }
    private func openLibraryDestination(_ value: LibraryDestination) {
        switch value {
        case .asset(let preview): previewAsset = preview
        case .info(let item): libraryInfo = item
        case .models: library.presentManagement()
        case .modelSelection(let open): open()
        }
    }
    private func restoreLibraryIfNeeded() {
        guard returnToLibrary else { return }
        returnToLibrary = false; libraryVisible = true
    }
    private var quickCommandEnabled: Bool {
        entry == .quick && (quick.category != .text || quick.textPresentation == .single) && !quickOwnerIsChanging && quick.canStart && !libraryVisible && !projectsVisible &&
        !languageVisible && !settingsVisible && !library.isPresented && previewAsset == nil && libraryInfo == nil &&
        filesRoute == nil && pendingFilesRoute == nil
    }
    private func canvasLibraryContent(_ mode: WorkflowCanvasLibraryMode,
                                      _ point: @escaping () -> CGPoint?,
                                      _ close: @escaping () -> Void) -> AnyView {
        AnyView(libraryBrowser(compact: true, at: point, onBack: close, canvasMode: mode, forCanvas: true))
    }

    @ViewBuilder private func libraryBrowser(compact: Bool, at point: @escaping () -> CGPoint?, onBack: (() -> Void)? = nil, canvasMode: WorkflowCanvasLibraryMode? = nil, forCanvas: Bool = false, headerOnly: Bool = false) -> some View {
        if let metadata {
            let sourceEntries: () -> [SharedLibraryBrowserEntry] = {
                if forCanvas, let category = canvasMode?.resourceCategory {
                    return workspaceAssetEntries.filter { $0.item.kind == .asset && category.contains($0.item.contentKind) }
                }
                _ = libraryEntries(forCanvas: forCanvas) // Refresh this consumer's exact owner before selecting.
                let candidates = libraryProjection(forCanvas: forCanvas).selection(canvasMode: canvasMode, family: nil)
                guard !forCanvas, let family = modelPickerCategory else { return candidates }
                return candidates.filter { value in
                    guard case .operation(_, let identity?) = value.selection else { return false }
                    let functions = SharedModelLibraryCard.functions(value)
                    if functions.contains(where: { $0.quickCategory == family }),
                       value.item.readiness == .available || library.snapshot?.runnableResources(identity: identity).isEmpty == false {
                        return true
                    }
                    return functions.contains { definition in
                        (pendingSettingsOperation == nil || pendingSettingsOperation == definition.id) &&
                        selectionModel.projectSession.supportsQuick(operationID: definition.id, identity: identity,
                            category: family, conversation: family == .text && quick.textPresentation == .chat)
                    }
                }
            }
            let collectAction: (([SharedLibraryBrowserEntry], Bool) -> Void)? = !forCanvas || canvasMode?.resourceCategory == nil ? nil : { values, collect in collectLibraryEntries(values, collect) }
            SharedLibraryBrowser(entries: headerOnly ? [] : sourceEntries(), store: metadata, compact: compact, allowsImport: canvasMode?.resourceCategory != nil, canvasMode:canvasMode,
                scopeDescription: ([!forCanvas ? modelPickerCategory.map { workflowText(language, "quick.requiredTask." + $0.rawValue) } : nil, model.manifest?.name ?? layoutText(language, "independent")].compactMap { $0 }).joined(separator: " · "),
                importTargetDescription: forCanvas ? canvasModel.manifest?.name ?? "—" : quickImportTitle,
                state: !forCanvas && modelPickerCategory != nil ? pickerState : (canvasMode.flatMap { canvasLibraryStates[$0] } ?? (compact ? compactLibraryState : fullLibraryState)),
                onCollect: collectAction,
                onUse: { useLibraryEntry($0, category: forCanvas ? nil : modelPickerCategory) }, onAdd: { value in
                    guard let insertionPoint = point() else { return }
                    beginAddingLibraryEntry(value, at: insertionPoint)
                },
                onPreview: { value in Task { await previewLibraryEntry(value) } },
                onExternalCopy: { value in Task { await openExternalLibraryCopy(value) } },
                onExport: { value, current in Task { await exportLibraryAsset(value, isCurrent: current) } }, readPreview: readLibraryPreview,
                onLocation: { value in Task { await showAssetLocation(value) } },
                onPrepare: prepareModel,
                onImport: { beginLibraryImport(forCanvas: forCanvas) }, onClose: { if let onBack { onBack() } else { libraryVisible = false } }, tagValidation: libraryTagValidation,
                queryContext: libraryQueryContext(forCanvas: forCanvas),
                annotationSave: libraryAnnotationSave)
                .importingFiles { canvasMode?.resourceCategory != nil ? captureLibraryImport(forCanvas: forCanvas) : nil }
                .quickModelSelection(!forCanvas && modelPickerCategory != nil, current: quickModelIdentity,
                    inventory: canvasMode == .nodes || modelPickerCategory != nil ? library.snapshot : nil,
                    reason: pickerReason,
                    preferred: quick.category == .text && quick.textPresentation == .chat
                        ? chat?.selectedSession?.configuration?.operationID : quick.draft?.node.operationID,
                    download: { op, identity in
                        guard let snapshot = library.snapshot,
                              let catalog = ModelLibraryModel.nodeDownloadEntry(operationID: op, identity: identity,
                                  catalog: snapshot.catalog) else { return false }
                        return ModelLibraryModel.acquisitionResources(catalog, snapshot: snapshot).isEmpty
                            && snapshot.runnableResources(identity: identity).isEmpty
                            && selectionModel.projectSession.explicitModelReadiness[identity] != .available
                    },
                    accepts: { op, identity in
                        guard !forCanvas, let family = modelPickerCategory else { return true }
                        return (pendingSettingsOperation == nil || pendingSettingsOperation == op) &&
                            selectionModel.projectSession.supportsQuick(operationID: op, identity: identity,
                            category: family, conversation: family == .text && quick.textPresentation == .chat)
                    }, needsFiles: { identity in
                        (library.snapshot?.runnableResources(identity: identity).count ?? 0) > 1
                    })
                .headerActionsOnly(headerOnly, entries: sourceEntries)
                .environment(\.workflowLibraryInsertionController, canvasModel.projectSession.workflow)
                .environment(\.workflowAssetDragNavigation, { marker in
                    assetDragNavigation(from: marker, expanded: !compact && !headerOnly)
                })
        } else {
            VStack(alignment: .leading) {
                Button(baselineText(language, "label.back"), systemImage: "chevron.left") {
                    if let onBack { onBack() } else { libraryVisible = false }
                }
                WorkbenchIssueText(raw: metadataIssue?.reason ?? "", key: metadataIssue?.code ?? "consistency.error.organization", arguments: metadataIssue?.arguments ?? [:]).textSelection(.enabled)
                Button(baselineText(language, "label.modelsAndDownloadsAction")) { libraryVisible = false; library.presentManagement() }
            }.padding()
        }
    }
    private func assetDragNavigation(from marker: NSView, expanded: Bool) -> WorkflowAssetDragMove? {
        guard let window = marker.window, window === commandScope.window, (!libraryVisible || modelPickerCategory == nil),
              !quickOwnerIsChanging, !canvasModel.projectSession.isChangingProject else { return nil }
        let releasePanel = expanded ? WorkbenchChildPanels.libraryDragExit(from: marker) : nil
        guard !expanded || (libraryVisible && releasePanel != nil) else { return nil }
        let originStore = canvasModel.projectSession.currentStore
        let destination = quick, targetStore = quickModel.projectSession.currentStore
        let targetCategory = destination.category, targetTextMode = destination.textPresentation
        let targetDraft = destination.draft?.id, targetChat = chat, sessionID = chat?.state.selectedSessionID
        let intent = navigationIntent
        return { [weak window] screen, activate in
            guard let window, window.isKeyWindow, window === commandScope.window, window.attachedSheet == nil,
                  NSApp.modalWindow == nil, !WorkbenchPopupOverlay.isPresented(on: window),
                  NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == window.windowNumber,
                  !quickOwnerIsChanging, !canvasModel.projectSession.isChangingProject, navigationIntent == intent,
                  originStore === canvasModel.projectSession.currentStore, targetStore === quickModel.projectSession.currentStore,
                  destination === quick, destination.category == targetCategory, destination.textPresentation == targetTextMode,
                  destination.draft?.id == targetDraft, chat === targetChat, chat?.state.selectedSessionID == sessionID,
                  let content = window.contentView,
                  content.bounds.contains(content.convert(window.convertPoint(fromScreen: screen), from: nil)) else { return false }
            if let releasePanel {
                guard releasePanel(screen) else { return false }
            } else if WorkbenchChildPanels.isPresented(on: window) { return false }

            guard entry == .workflow, assetNavigationTarget.contains(screen, in: window) else { return false }
            if activate {
                guard !WorkbenchChildPanels.isPresented(on: window), !libraryVisible, controlsEnabled else { return false }
                navigate(to: .quick)
            }
            return true
        }
    }

    private var workspaceAssetEntries:[SharedLibraryBrowserEntry] {
        guard let controller = canvasModel.projectSession.workflow else { return [] }
        let saved = libraryEntries(forCanvas: true).filter { $0.item.kind == .asset && $0.metadataSnapshot?.projectID == controller.projectID && $0.metadataSnapshot?.instanceID == controller.projectInstanceID }
        let references=Set(saved.compactMap { $0.metadataSnapshot?.record?.reference })
        let projected=WorkflowLibraryValue.entries(controller,language:language,excludingSaved:references,library:metadata,indexedSaved:saved.compactMap(\.metadataSnapshot))
        let regular = (saved + projected).map { entry in
            var result = entry
            if let snapshot = entry.metadataSnapshot {
                result.collected = controller.assetCollection?.contains(asset: snapshot.asset) ?? true
                result.collectionSource = snapshot.record.map { .asset($0.reference) }
            } else if let runtime = entry.runtimeValue, let record = controller.runs.first(where: { $0.id == runtime.call.address.runID })?.planCheckpoint?.records.first(where: { $0.id == runtime.call.stepID }),
                      let source = try? WorkflowRuntimeAssetSource.capture(record, port: runtime.port) {
                result.collectionSource = runtime.reference.map(WorkflowLibrarySource.asset) ?? .runtime(source)
                result.collected = result.collectionSource.map(controller.isCollected) ?? false
            }
            return result
        }
        let visibleSources = Set(regular.compactMap { $0.collectionSource?.key })
        return regular + WorkflowLibraryValue.collectedEntries(controller, language: language, library: metadata).filter { !visibleSources.contains($0.collectionSource?.key ?? "") }
    }
    private func collectLibraryEntries(_ values: [SharedLibraryBrowserEntry], _ collect: Bool) {
        guard let controller = canvasModel.projectSession.workflow, let owner = controller.assetLibraryOwner else { return }
        let validations = values.map(libraryTagValidation)
        Task {
            do {
                var sources: [WorkflowLibrarySource] = []
                for (value, validate) in zip(values, validations) {
                    try validate()
                    if let source = value.collectionSource { sources.append(source) }
                    else if let asset = value.metadataSnapshot {
                        sources.append(.asset(try await controller.services.store.pinWorkflowAsset(asset.asset.id)))
                    } else { throw WorkflowIssue(workflowText(language, "container.stale"), code: "container.stale") }
                }
                for validate in validations { try validate() }
                try await controller.setCollected(sources, collected: collect, owner: owner)
                await refreshLibrary(checkModels: false)
            } catch { controller.reportIssue(.init(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
        }
    }
    private func libraryTagValidation(_ value: SharedLibraryBrowserEntry) -> () throws -> Void {
        let intent = navigationIntent
        if let runtime = value.runtimeValue {
            let owner = canvasModel.projectSession, controller = canvasModel.projectSession.workflow
            let store = owner.currentStore, epoch = owner.navigationEpoch
            return {
                guard navigationIntent == intent, owner.canEditLibraryMetadata, owner.currentStore === store,
                      owner.navigationEpoch == epoch, let controller, owner.workflow === controller,
                      runtime.isCurrent(in: controller) else { throw SharedLibraryError.staleAnnotation }
            }
        }
        if let identity = assetIdentity(value.selection) {
            let sessions = projectOwners
            let matches = sessions.filter { session in
                session.manifest?.id == identity.0 && (identity.1 == nil || session.manifest?.effectiveInstanceID == identity.1)
            }
            guard let owner = matches.first, let store = owner.currentStore,
                  Set(matches.compactMap { $0.manifest?.effectiveInstanceID }).count == 1 else {
                return { throw WorkflowIssue("Metadata target unavailable", code: "consistency.ownedIssue.e4") }
            }
            let instance = owner.manifest?.effectiveInstanceID, epoch = owner.navigationEpoch
            return {
                guard navigationIntent == intent, owner.canEditLibraryMetadata,
                      owner.currentStore === store, owner.navigationEpoch == epoch,
                      owner.manifest?.effectiveInstanceID == instance,
                      owner.manifest?.assets.contains(where: { $0.id == identity.2 }) == true else {
                    throw WorkflowIssue("Metadata target changed", code: "consistency.ownedIssue.e5")
                }
            }
        }
        return { guard navigationIntent == intent else { throw WorkflowIssue("Library page changed", code: "consistency.ownedIssue.e6") } }
    }
    private func libraryQueryContext(forCanvas: Bool) -> SharedLibraryQueryContext {
        let owner = forCanvas || entry == .workflow ? canvasModel : quickModel
        return .init(projectID: owner.manifest?.id, instanceID: owner.manifest?.effectiveInstanceID)
    }
    private func libraryAnnotationSave(_ value: SharedLibraryBrowserEntry) -> SharedLibraryAnnotationSave? {
        guard let identity = assetIdentity(value.selection), let snapshot = value.metadataSnapshot else { return nil }
        let sessions = projectOwners
        guard let session = sessions.first(where: { $0.manifest?.effectiveInstanceID == snapshot.instanceID && $0.manifest?.id == identity.0 }),
              let owner = session.currentStore else { return nil }
        let validation = libraryTagValidation(value)
        return { expected, name, note, favorite in
            try validation()
            try await session.saveAssetAnnotations(owner: owner, expected: expected, name: name, note: note, isFavorite: favorite)
            await refreshLibrary(checkModels: false)
        }
    }
    private func refreshLibrary(checkModels: Bool) async {
        let generation = UUID(); libraryRefreshGeneration = generation
        quickModel.projectSession.refreshWorkflowModels()
        if model.projectSession !== quickModel.projectSession { model.projectSession.refreshWorkflowModels() }
        let installationSnapshot = await library.library.snapshot()
        let quickDemand = Set([quickModelIdentity].compactMap { $0 }.filter { !$0.isEmpty })
        quickModel.projectSession.observeModelAvailability(installationSnapshot,
            demanded: quickDemand.union(quickModel.projectSession.openGraphModelIdentities))
        if model.projectSession !== quickModel.projectSession {
            model.projectSession.observeModelAvailability(installationSnapshot, demanded: model.projectSession.openGraphModelIdentities)
        }
        guard !Task.isCancelled else { return }
        if checkModels {
            await checkDemandReadiness(picker: pickerDemand(in: installationSnapshot))
        } else if modelPickerCategory != nil, libraryVisible {
            let pending = pickerDemand(in: installationSnapshot)
            if !pending.isEmpty { await selectionModel.projectSession.checkExplicitModelReadiness(for: pending) }
        }

        let otherStore = model.projectSession.currentStore
        var snapshots = [await automaticQuick.store.snapshot()]
        if let otherStore, otherStore !== automaticQuick.store {
            let snapshot = await otherStore.snapshot()
            guard model.projectSession.currentStore === otherStore,
                  model.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID else { return }
            snapshots.append(snapshot)
        }
        guard model.projectSession.currentStore === otherStore else { return }
        guard snapshots.allSatisfy({ incoming in
            projects.first(where: { $0.effectiveInstanceID == incoming.effectiveInstanceID })
                .map { incoming.revision >= $0.revision } ?? true
        }) else { return }
        var projected: [String: ProjectAssetMetadataSnapshot] = [:]
        var owners = [automaticQuick.store]
        if let otherStore, otherStore !== automaticQuick.store { owners.append(otherStore) }
        for owner in owners {
            if let values = try? await owner.libraryMetadataSnapshots() {
                let current = await owner.snapshot()
                guard snapshots.contains(where: { $0.effectiveInstanceID == current.effectiveInstanceID && $0.revision == current.revision }) else { return }
                for value in values { projected["asset-instance:" + value.instanceID.uuidString + ":" + value.asset.id.uuidString] = value }
            }
        }
        guard !Task.isCancelled, libraryRefreshGeneration == generation, model.projectSession.currentStore === otherStore else { return }
        // This projection owns at most the currently open project and automatic quick project.
        // A newer refresh, project switch, or closing instance replaces the entire map.
        cachedProjects = snapshots; libraryMetadata = projected

    }
    private func viewCollectedResult(_ receipt: WorkflowController.CollectionReceipt) throws {
        let owners = projectOwners.filter { $0.manifest?.effectiveInstanceID == receipt.target.instanceID }
        guard owners.count == 1, let owner = owners.first, owner.canEditLibraryMetadata,
              let manifest = owner.manifest, let destination = receipt.viewDestination(in: manifest),
              let asset = manifest.assets.first(where: { $0.id == destination.assetID }),
              let destinationModel = [model, automaticQuickModel].first(where: { $0.projectSession === owner }) else {
            throw WorkflowIssue(workflowText(language, "quick.collect.reopen"), code: "quick.collect.reopen")
        }
        guard entry == .quick, let window = commandScope.window, window.isVisible else {
            throw WorkflowIssue(workflowText(language, "workflow.viewer.ownerUnavailable"), code: "workflow.viewer.ownerUnavailable")
        }
        destinationModel.viewers.library = metadata
        try destinationModel.viewers.open(.init(title: asset.name, subtitle: receipt.target.name, value: .asset(destination)),
            model: destinationModel, language: language, ownerWindow: window)
    }

    private var quickSurface: some View {
        let owner = quick.store.rootURL.standardizedFileURL.path
        let installations: [String: ModelID] = quickModelIdentity.flatMap { identity in
            quickModel.projectSession.workflowInstallationID(for: identity).map { [identity: $0] }
        } ?? [:]
        return QuickGenerationView(quick: quick, model: quickModel,
                    selectedResults: Binding(get: { quickPreviewSelections[owner] ?? [:] },
                        set: { quickPreviewSelections[owner] = $0 }), onChooseModel: { openModelChoices(quick.category) },
                    onSettingsToCanvas: { draft in sendToCanvas { source in await settingsToCanvas(draft, from: source) } },
                    onResultToCanvas: continueOnCanvas,
                    onValueToCanvas: { value in sendToCanvas { source in await valueToCanvas(value, from: source) } },
                    onRecoverModel: { presentQuickModelSelection(expectedIdentity: quickModelIdentity, preservingConfiguration: true) },
                    onOpenLibrary: { openLibrary(.assets, forCanvas: false) },
                    onImportAsset: { beginLibraryImport(forCanvas: false) },
                    importTargetTitle: quickImportTitle,
            onAssetsChanged: { Task { await refreshLibrary(checkModels: false) } },
                    showTransferNotice: pictureVisit == ObjectIdentifier(quick) && !pictureSubmitted && pendingPicture == nil,
                    canvasIntent: navigationIntent, collectionProject: model.projectSession, independentQuick: quickModel === automaticQuickModel,
                    onViewCollected: viewCollectedResult,
                    onResolveSharedAsset: { projectID, instanceID in
                        try await store(for: projectID, instanceID: instanceID)
                    }, textWorkspaceActions: AnyView(singleTextActions))
                    .environment(\.workflowModelPreparation, library.nodePreparationPresentation)
                    .environment(\.workflowModelInstallations, installations)
                    .id(quick.store.rootURL.standardizedFileURL.path)
                    .disabled(quickOwnerIsChanging)
    }

    private func checkDemandReadiness(picker: Set<String>) async {
        let quickIDs = Set([quickModelIdentity].compactMap { $0 }.filter { !$0.isEmpty }).union(picker)
        let quickOwner = selectionModel.projectSession
        let canvasOwner = canvasModel.projectSession
        if quickOwner === canvasOwner {
            await quickOwner.checkExplicitModelReadiness(for: quickIDs.union(graphModelIdentities))
        } else {
            let canvasIDs = graphModelIdentities
            async let quickCheck: Void = quickOwner.checkExplicitModelReadiness(for: quickIDs)
            async let canvasCheck: Void = canvasOwner.checkExplicitModelReadiness(for: canvasIDs)
            _ = await (quickCheck, canvasCheck)
        }
    }
    /// Only an explicit model/settings selection changes the future chat configuration.
    private func applySelectedModelToChat() {
        guard quick.category == .text, let node = quick.draft?.node else { return }
        guard selectionModel.projectSession.supportsQuick(operationID: node.operationID, identity: node.parameters["modelID"]?.string ?? "", category: .text, conversation: true) else {
            // The selected legacy model has single-turn semantics. Show its real
            // surface rather than silently retaining a different chat model.
            captureChatReading()
            quick.selectTextPresentation(.single)
            return
        }
        guard quick.textPresentation == .chat, let chat else { return }
        do {
            let sessionID = try chat.state.selectedSessionID ?? chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation"))
            try chat.selectModelConfiguration(node, sessionID: sessionID)
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }

    private func prepareQuickSelection(_ controller: QuickGenerationController, operation: String,
                                       identity: String, installation: ModelID?) throws -> @MainActor () -> Bool {
        if let pendingPicture, !matchesSource(pendingPicture) || pendingPicture.originals != controller.state.drafts {
            throw WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
        }
        if let pendingPicture, controller.category == .image {
            return try controller.prepareImageTransfer(pendingPicture.text, operationID: operation, modelID: identity, installation: installation)
        }
        return try controller.prepareModelSelection(operationID: operation, modelID: identity)
    }

    /// Temporary selection never writes the ordinary Quick draft or its navigation.
    private func selectModel(operation: String, identity: String, chatOnly: Bool = false,
                             prepared: (@MainActor () -> Bool)? = nil) throws {
        try Task.checkCancellation()
        if usesTemporaryChat || chatOnly, let chat {
            guard selectionModel.projectSession.supportsQuick(operationID: operation, identity: identity, category: .text, conversation: true),
                  let node = ChatNewConversation.configuration(operation: operation, identity: identity, language: language) else {
                throw WorkflowIssue("临时聊天需要支持有序消息的文字模型；其他能力请返回普通快速生成。", code: "consistency.ownedIssue.e7")
            }
            try chat.selectModelConfiguration(node, sessionID: try chat.state.selectedSessionID ?? chat.newSession(title: workflowText(language, "quick.textWorkspace.newConversation")))
            return
        }
        captureChatReading()
        if let pendingPicture, !matchesSource(pendingPicture) || pendingPicture.originals != quick.state.drafts {
            self.pendingPicture = nil
            throw WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
        }
        if let pendingPicture, quick.category == .image {
            let commit = try prepared ?? prepareQuickSelection(quick, operation: operation, identity: identity, installation: quickModel.projectSession.workflowSelection(operation: operation, manual: identity).installation)
            self.pendingPicture = nil
            let owner = quickModel.projectSession
            let installation = owner.workflowInstallationID(for: identity)
            let before = owner.workflowSelection(operation: operation, manual: identity).installation
            let token = UUID()
            pictureCheck = token
            Task { @MainActor in
                let ok = await owner.verifyPictureTarget(identity)
                guard pictureCheck == token else { return }
                pictureCheck = nil
                guard matchesSource(pendingPicture), !Task.isCancelled, quick.category == .image,
                      quickModel.projectSession === owner, owner.currentStore === quick.store,
                      owner.workflowInstallationID(for: identity) == installation else { return }
                let current = owner.workflowSelection(operation: operation, manual: identity)
                guard current.installation == before else { return }
                guard ok, current.blocker == nil, owner.supportsQuick(operationID: operation,
                      identity: identity, category: .image, conversation: false) else {
                    self.pendingPicture = pendingPicture
                    if !libraryVisible && !library.isPresented { openModelChoices(.image) }
                    return
                }
                guard commit() else {
                    issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
                    return
                }
            }
            return
        }
        guard prepared?() ?? quick.select(operationID: operation, modelID: identity) else {
            pendingPicture = nil
            throw WorkflowIssue(quick.error ?? t("targetChanged"), code: quick.errorCode ?? "refinement.shell.targetChanged",
                                arguments: quick.errorArguments)
        }
        if quick.category != .image { applySelectedModelToChat() }
    }
    private func useLibraryEntry(_ value: SharedLibraryBrowserEntry, category: QuickCategory?) {
        guard !quickOwnerIsChanging else { issueValue = WorkflowIssue("项目正在切换，当前快速草稿未改变。", code: "refinement.shell.quickProjectChanging"); return }
        guard case .operation(let operation, let id) = value.selection,
              let id, WorkflowRegistry.standard.operation(operation)?.definition.modelKind != nil else { presentLibraryDestination(.info(value)); return }
        if let pending = pendingSettingsOperation, pending != operation {
            issueValue = WorkflowIssue("Incompatible task", code: "quick.incompatibleTask"); return
        }
        if let family = category,
           !selectionModel.projectSession.supportsQuick(operationID: operation, identity: id, category: family,
                conversation: family == .text && quick.textPresentation == .chat) { issueValue = WorkflowIssue("Incompatible task", code: "quick.incompatibleTask"); return }
        let owner = selectionModel.projectSession
        let readiness = owner.explicitModelReadiness[id] ?? .unknown
        let files = library.snapshot?.runnableResources(identity: id) ?? []
        // A click can precede the picker's first validation. If one exact video
        // installation is already bound, verify that one in place like a preset.
        let checkFirstSelection = category == .video && quick.category == .video && libraryVisible &&
            readiness == .unknown && files.count == 1 &&
            owner.workflowSelection(operation: operation, manual: id).installation == files.first?.record.id &&
            owner.workflowSelection(operation: operation, manual: id).blocker == nil
        if (readiness != .available && !checkFirstSelection) || files.count > 1 {
            // The catalog is an intent, not a committed selection. Keep the old
            // configuration/input intact until the exact installation is accepted.
            let store = owner.currentStore, controller = quick, draft = quick.draft
            let generation = controller.modelSelectionGeneration
            let sessionID = chat?.state.selectedSessionID, temporary = usesTemporaryChat, intent = navigationIntent
            let identity = quickModelIdentity, configuration = chat?.selectedSession?.configuration
            let transfer = pendingPicture
            presentLibraryDestination(.modelSelection {
                guard pendingPicture?.intent == transfer?.intent, transfer.map(matchesSource) ?? true,
                      !quickOwnerIsChanging, navigationIntent == intent,
                      selectionModel.projectSession === owner, owner.currentStore === store,
                      quick === controller, quick.draft == draft, controller.modelSelectionGeneration == generation,
                      chat?.state.selectedSessionID == sessionID, usesTemporaryChat == temporary,
                      quickModelIdentity == identity, chat?.selectedSession?.configuration == configuration else { issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return }
                presentQuickModelSelection(expectedIdentity: id, operation: operation)
            })
            returnToLibrary = false
        } else if pendingSettingsOperation != nil || checkFirstSelection {
            // A cached card can outlive its file or bookmark while the picker is open.
            let target = quick, draft = quick.draft, generation = quick.modelSelectionGeneration
            let intent = navigationIntent, token = UUID(), wasVisible = libraryVisible
            quickSelectionToken = token
            let before = owner.workflowSelection(operation: operation, manual: id)
            let selected = owner.workflowInstallationID(for: id)
            Task { @MainActor in
                let verified = await owner.verifyPictureTarget(id)
                guard !Task.isCancelled, quickSelectionToken == token, navigationIntent == intent,
                      libraryVisible == wasVisible, !quickOwnerIsChanging, quick === target, quickModel.projectSession === owner,
                      owner.currentStore === target.store, target.draft == draft,
                      target.modelSelectionGeneration == generation else { return }
                guard verified, before.blocker == nil, owner.workflowInstallationID(for: id) == selected,
                      owner.workflowSelection(operation: operation, manual: id) == before else {
                    issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return
                }
                do { try selectModel(operation: operation, identity: id); navigate(to: .quick); libraryVisible = false }
                catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            }
        } else {
            do { try selectModel(operation: operation, identity: id) }
            catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed"); return }
            navigate(to: .quick); libraryVisible = false
        }
    }
    private func useNode(_ node: WorkflowNode) {
        let token = UUID()
        canvasTransferToken = token
        guard !quickOwnerIsChanging else { issueValue = WorkflowIssue("项目正在切换，当前快速草稿未改变。", code: "refinement.shell.quickProjectChanging"); return }
        guard entry == .workflow, !canvasModel.projectSession.isChangingProject,
              quickModel.projectSession.currentStore === quick.store,
              let controller = canvasModel.projectSession.workflow,
              controller.graph?.nodes.contains(node) == true else {
            issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
            return
        }
        // Connected values are not silently guessed from stale history; the graph is untouched.
        guard controller.graph?.connections.contains(where: { $0.targetNode == node.id }) != true else {
            issueValue = WorkflowIssue("此节点包含连线输入。请先把所需结果存为素材，再在快速界面显式选择；未忽略连线或修改原节点。", code: "refinement.shell.connectedInput"); return
        }
        if let id = node.parameters["modelID"]?.string, !id.isEmpty {
            guard WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: id) else {
                issueValue = WorkflowIssue("Model does not match operation.", code: "workflow.node.prepare.identityMismatch")
                return
            }
            applyNodeSettings(node, verified: [:])
            return
        }
        guard node.parameters["modelID"] == nil || node.parameters["modelID"] == .text(""),
              QuickCategory.category(for: node.operationID) != nil else {
            issueValue = WorkflowIssue("Model does not match operation.", code: "workflow.node.prepare.identityMismatch")
            return
        }
        guard let scope = controller.canvasInsertionTarget() else {
            issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
            return
        }
        let target = quick, owner = quickModel.projectSession, intent = navigationIntent
        let generation = target.modelSelectionGeneration, draft = target.draft
        func current() -> Bool {
            !Task.isCancelled && canvasTransferToken == token && entry == .workflow && navigationIntent == intent &&
                !canvasModel.projectSession.isChangingProject && canvasModel.projectSession.workflow === controller &&
                controller.isCurrent(scope) && controller.graph?.nodes.contains(node) == true &&
                controller.graph?.connections.contains(where: { $0.targetNode == node.id }) == false &&
                !quickOwnerIsChanging && quick === target && quickModel.projectSession === owner &&
                owner.currentStore === target.store && target.modelSelectionGeneration == generation && target.draft == draft
        }
        Task { @MainActor in
            guard let verified = await owner.verifiedQuickInstallations(for: node, isCurrent: current),
                  current() else { return }
            applyNodeSettings(node, verified: verified)
        }
    }
    private func applyNodeSettings(_ node: WorkflowNode, verified: [String: ModelID]) {
        guard quick.useSettings(node, verifiedInstallations: verified) else {
            issueValue = WorkflowIssue(quick.error ?? t("targetChanged"), code: quick.errorCode ?? "refinement.shell.targetChanged",
                                       arguments: quick.errorArguments)
            return
        }
        navigate(to: .quick)
    }
    private func store(for projectID: UUID, instanceID: UUID? = nil) async throws -> ProjectStore {
        var candidates: [(ProjectStore, ProjectManifest)] = [(automaticQuick.store, await automaticQuick.store.snapshot())]
        if let current = model.projectSession.currentStore, current !== automaticQuick.store {
            candidates.append((current, await current.snapshot()))
        }
        guard let resolved = SharedLibraryProjection.resolvedInstanceID(projectID: projectID,
            instanceID: instanceID, projects: candidates.map { $0.1 }),
            let found = candidates.first(where: { $0.1.effectiveInstanceID == resolved }) else {
            throw WorkflowIssue(instanceID == nil ? "Legacy drop has no instance identity." : "The owning project instance has closed.", code: instanceID == nil ? "library.failure.legacyDropInstance" : "library.failure.instanceClosed")
        }
        return found.0
    }
    private func assetIdentity(_ selection: SharedLibraryBrowserSelection) -> (UUID, UUID?, UUID)? {
        switch selection {
        case .asset(let projectID, let assetID): return (projectID, nil, assetID)
        case .assetInstance(let projectID, let instanceID, let assetID): return (projectID, instanceID, assetID)
        default: return nil
        }
    }
    private func previewLibraryEntry(_ value: SharedLibraryBrowserEntry, allowPin:Bool=false) async {
        guard let previewWindow = commandScope.window, previewWindow.isKeyWindow else { return }
        if let runtime=value.runtimeValue {
            guard let controller=canvasModel.projectSession.workflow,runtime.isCurrent(in:controller) else { issueValue = WorkflowIssue(t("runtimeUnavailable"), code: "refinement.shell.runtimeUnavailable");return }
            do { canvasModel.viewers.library=metadata;try canvasModel.viewers.open(.init(title:value.item.title,subtitle:value.item.detail,value:runtime.value,call:runtime.call,port:runtime.port,usesCallTitle: true,runtimeSource:runtime.source),model:canvasModel,language:language,ownerWindow:previewWindow) }
            catch { issueValue = error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            return
        }
        let request = UUID(); previewNavigationRequest = request
        let intent = navigationIntent
        failedAssetRoute = nil
        guard let identity = assetIdentity(value.selection) else { presentLibraryDestination(.info(value)); return }
        let owners = projectOwners.filter {
            $0.manifest?.id == identity.0 && (identity.1 == nil || $0.manifest?.effectiveInstanceID == identity.1)
        }
        guard Set(owners.compactMap { $0.manifest?.effectiveInstanceID }).count == 1,
              let owner = owners.first, let source = owner.currentStore else {
            issueValue = WorkflowIssue("Source instance unavailable or ambiguous.", code: "library.failure.instanceAmbiguous"); return
        }
        let epoch = owner.navigationEpoch
        @MainActor func current() -> Bool {
            !Task.isCancelled && navigationIntent == intent && previewNavigationRequest == request &&
                owner.currentStore === source && owner.navigationEpoch == epoch && owner.canEditLibraryMetadata
        }
        do {
            guard current() else { return }
            let content = try await source.readOnlyAsset(id: identity.2, reference: value.metadataSnapshot?.record?.reference)
            guard current(), content.token.projectID == identity.0,
                  identity.1 == nil || content.token.instanceID == identity.1 else { return }
            guard let owningModel = [model,automaticQuickModel].first(where: { $0.projectSession === owner }) else { return }
            owningModel.viewers.library = metadata
            try owningModel.viewers.open(.init(title:value.item.title, subtitle:value.item.detail, resource:content.token), model:owningModel, language:language, ownerWindow:previewWindow)
        } catch {
            guard current() else { return }
            let snapshot = await source.snapshot()
            guard current() else { return }
            if snapshot.assets.contains(where: { $0.id == identity.2 }) {
                failedAssetRoute = .init(store: source, instanceID: snapshot.effectiveInstanceID, assetID: identity.2)
            }
            issueValue = error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }
    private func readLibraryPreview(_ value: SharedLibraryBrowserEntry) async throws -> ProjectReadOnlyContent {
        if let runtime = value.runtimeValue {
            guard let controller = canvasModel.projectSession.workflow, runtime.isCurrent(in: controller),
                  let reference = runtime.reference else { throw WorkflowIssue(t("noRuntimeFile"), code: "refinement.shell.noRuntimeFile") }
            let source = try await store(for: runtime.projectID, instanceID: runtime.instanceID)
            let result = try await source.readOnlyAsset(id: reference.assetID, reference: reference)
            guard runtime.isCurrent(in: controller), canvasModel.projectSession.workflow === controller else { throw WorkflowIssue(t("resultChanged"), code: "refinement.shell.resultChanged") }
            try Task.checkCancellation(); return result
        }
        guard let identity = assetIdentity(value.selection) else { throw WorkflowIssue(t("noFilePreview"), code: "refinement.shell.noFilePreview") }
        let source = try await store(for: identity.0, instanceID: identity.1)
        let result = try await source.readOnlyAsset(id: identity.2, reference: value.metadataSnapshot?.record?.reference)
        _ = try await store(for: result.token.projectID, instanceID: result.token.instanceID)
        try Task.checkCancellation()
        return result
    }
    private func exportLibraryAsset(_ value: SharedLibraryBrowserEntry, isCurrent: @escaping () -> Bool) async {
        let intent = navigationIntent, owner = displayedOwner, epoch = displayedOwner.projectSession.navigationEpoch
        do {
            guard isCurrent() else { throw WorkflowIssue(systemMenuText(language, "stale"), code: "systemMenu.stale") }
            let content = try await readLibraryPreview(value)
            let source = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            guard isCurrent(), navigationIntent == intent, displayedOwner === owner, owner.projectSession.navigationEpoch == epoch else { throw WorkflowIssue(systemMenuText(language, "stale"), code: "systemMenu.stale") }
            let panel = NSSavePanel(); panel.title = systemMenuText(language, "export")
            panel.nameFieldStringValue = content.metadata.asset.name
            if let type = UTType(mimeType: content.token.mediaType), let suffix = type.preferredFilenameExtension {
                panel.allowedContentTypes = [type]; panel.nameFieldStringValue = suggestedExternalCopyName(content.metadata.asset.name, suffix: suffix)
            }
            guard await panel.begin() == .OK, let destination = panel.url else { return }
            guard isCurrent(), navigationIntent == intent, displayedOwner === owner, owner.projectSession.navigationEpoch == epoch else { throw WorkflowIssue(systemMenuText(language, "stale"), code: "systemMenu.stale") }
            _ = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            try await source.exportReadOnlyCopy(content.token, to: destination)
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    private func openExternalLibraryCopy(_ value: SharedLibraryBrowserEntry) async {
        do {
            let content = try await readLibraryPreview(value)
            let source = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            let extensions = ["text/plain":"txt", "text/markdown":"md", "image/png":"png", "image/jpeg":"jpg",
                "video/mp4":"mp4", "audio/wav":"wav", "audio/x-caf":"caf", "application/pdf":"pdf",
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document":"docx"]
            guard let suffix = extensions[content.token.mediaType] else {
                throw WorkflowIssue(t("externalUnsupported"), code: "refinement.shell.externalUnsupported")
            }
            let panel = NSSavePanel(); panel.title = workspaceText(language, "externalCopy")
            panel.nameFieldStringValue = suggestedExternalCopyName(content.metadata.asset.name, suffix: suffix)
            if let type = UTType(filenameExtension: suffix) { panel.allowedContentTypes = [type] }
            guard await panel.begin() == .OK, let destination = panel.url else { return }
            _ = try await store(for: content.token.projectID, instanceID: content.token.instanceID)
            try await source.exportReadOnlyCopy(content.token, to: destination)
            guard NSWorkspace.shared.open(destination) else {
                issueValue = WorkflowIssue("The independent copy was saved, but NSWorkspace could not open it: " + destination.path,
                    code: "refinement.shell.externalCopyOpenFailed")
                issueArguments = ["path": destination.path]
                return
            }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    private func showAssetLocation(_ value: SharedLibraryBrowserEntry) async {
        guard let identity = assetIdentity(value.selection) else { return }
        do {
            var active = [(ProjectStore, ProjectManifest)]()
            if let current = automaticQuickModel.projectSession.currentStore {
                active.append((current, await current.snapshot()))
            }
            if let current = model.projectSession.currentStore,
               !active.contains(where: { $0.0 === current }) {
                active.append((current, await current.snapshot()))
            }
            guard let resolved = SharedLibraryProjection.resolvedInstanceID(projectID: identity.0,
                    instanceID: identity.1, projects: active.map { $0.1 }),
                  let source = active.first(where: { $0.1.effectiveInstanceID == resolved })?.0 else {
                throw WorkflowIssue("所属项目尚未打开，请从项目入口打开后再查看文件位置。", code: "consistency.ownedIssue.e8")
            }
            let snapshot = await source.snapshot()
            guard snapshot.id == identity.0,
                  snapshot.assets.contains(where: { $0.id == identity.2 }),
                  (automaticQuickModel.projectSession.currentStore === source &&
                   automaticQuickModel.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID) ||
                  (model.projectSession.currentStore === source &&
                   model.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID) else {
                throw WorkflowIssue("所属项目尚未打开，请从项目入口打开后再查看文件位置。", code: "consistency.ownedIssue.e8")
            }
            let route = FilesRoute(store: source, instanceID: snapshot.effectiveInstanceID, assetID: identity.2)
            if libraryVisible {
                returnToLibrary = true; pendingFilesRoute = route; libraryVisible = false
            } else { filesRoute = route }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    private func prepareModel(_ value: SharedLibraryBrowserEntry) {
        guard case .operation(let id, let modelID) = value.selection, let kind = WorkflowRegistry.standard.operation(id)?.definition.modelKind else { presentLibraryDestination(.info(value)); return }
        if let modelID, let catalog = ModelLibraryModel.nodeDownloadEntry(operationID: id, identity: modelID, catalog: library.catalog) {
            let owner = selectionModel.projectSession, controller = quick, store = selectionModel.projectSession.currentStore
            let draft = controller.draft, temporary = usesTemporaryChat, selectedChatID = chat?.state.selectedSessionID
            let generation = controller.modelSelectionGeneration
            let currentMessage = chat?.selectedSession?.draft
            let configuration = chat?.selectedSession?.configuration, intent = navigationIntent, sourceEntry = entry
            let identity = quickModelIdentity, presentation = controller.textPresentation, category = controller.category
            let selectedOperation = category == .text && presentation == .chat ? configuration?.operationID ?? draft?.node.operationID : draft?.node.operationID
            let conversation = category == .text && presentation == .chat
            let picture = category == .image ? pendingPicture : nil
            let matchesDraft = selectedOperation == id && identity == modelID
            let canReturn = sourceEntry == .quick && !temporary && !controller.isRunning &&
                (pendingSettingsOperation == nil || pendingSettingsOperation == id) &&
                owner.supportsQuick(operationID: id, identity: modelID, category: category, conversation: conversation)
            let attachments = chat?.selectedSession?.attachments
            let pendingSpeech = chat?.selectedSession?.pendingSpeechDraft
            let title = workspaceDisplayName(selectionModel) + " · " +
                (conversation ? chat?.selectedSession?.title ?? CommonText.chat.text(language)
                              : workflowText(language, "quick.category.\(category.rawValue)"))
            let isCurrent: @MainActor () -> Bool = {
                !quickOwnerIsChanging && !temporaryChatChanging && selectionModel.projectSession === owner && owner.currentStore === store && quick === controller
                    && controller.modelSelectionGeneration == generation
                    && (picture.map(matchesSource) ?? true)
                    && temporary == usesTemporaryChat && controller.draft == draft && quickModelIdentity == identity
                    && chat?.selectedSession?.draft == currentMessage
                    && chat?.selectedSession?.attachments == attachments && chat?.selectedSession?.pendingSpeechDraft == pendingSpeech
                    && !controller.isRunning && (!conversation || chat?.isBusy != true)
                    && chat?.state.selectedSessionID == selectedChatID && chat?.selectedSession?.configuration == configuration
                    && navigationIntent == intent && entry == sourceEntry && controller.textPresentation == presentation && controller.category == category
            }
            presentLibraryDestination(.modelSelection {
                if canReturn {
                    Task {
                        guard !Task.isCancelled, isCurrent() else { return }
                        await library.requestNodeAcquisition(operationID: id, identity: modelID, title: title, isCurrent: isCurrent) { installation, authorized in
                            guard authorized(), isCurrent() else { throw WorkflowIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                            var commit: (@MainActor () -> Bool)?
                            _ = try await owner.selectWorkflowInstallation(id: installation) { choice in
                                guard authorized(), isCurrent(), choice.id == modelID, choice.kind == kind else { throw WorkflowIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                                if let picture {
                                    commit = try controller.prepareImageTransfer(picture.text, operationID: id, modelID: modelID, installation: installation)
                                } else if !matchesDraft, !conversation {
                                    commit = try prepareQuickSelection(controller, operation: id, identity: modelID, installation: installation)
                                }
                            }
                            guard !Task.isCancelled, authorized(), isCurrent(), owner.workflowInstallationID(for: modelID) == installation else {
                                throw WorkflowIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                            }
                            // Explicit return is allowed to choose a new model, never to submit.
                            // Reconnecting the same variant must preserve the current parameters.
                            if picture != nil {
                                guard commit?() == true else { throw WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged") }
                                pendingPicture = nil
                            } else if !matchesDraft { try selectModel(operation: id, identity: modelID, chatOnly: conversation, prepared: commit) }
                            else if category == .image, pendingPicture != nil { applyPicturePrompt() }
                            returnToLibrary = false
                        }
                    }
                } else { library.requestAcquisition(catalogIDs: [catalog.id]) }
            })
            return
        }
        // Compatibility configurations use the same owner-checked picker as
        // ordinary model selection. A file panel must not bind into a later chat.
        let owner = selectionModel.projectSession, store = selectionModel.projectSession.currentStore, controller = quick
        let draft = controller.draft, session = chat?.state.selectedSessionID, configuration = chat?.selectedSession?.configuration
        let generation = controller.modelSelectionGeneration
        let identity = quickModelIdentity, temporary = usesTemporaryChat, intent = navigationIntent, sourceEntry = entry
        let category = controller.category, presentation = controller.textPresentation
        let recoverCurrent = modelID != nil && modelID == identity
        presentLibraryDestination(.modelSelection {
            guard !quickOwnerIsChanging, !temporaryChatChanging, selectionModel.projectSession === owner,
                  owner.currentStore === store, quick === controller, controller.draft == draft,
                  controller.modelSelectionGeneration == generation,
                  chat?.state.selectedSessionID == session, chat?.selectedSession?.configuration == configuration,
                  quickModelIdentity == identity, usesTemporaryChat == temporary, navigationIntent == intent,
                  entry == sourceEntry, controller.category == category, controller.textPresentation == presentation else {
                issueValue = WorkflowIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return
            }
            presentQuickModelSelection(expectedIdentity: modelID, preservingConfiguration: recoverCurrent)
        })
    }

    /// Capture at the command boundary, before any file-panel suspension.
    private func beginLibraryImport(forCanvas: Bool) {
        guard let command = captureLibraryImport(forCanvas: forCanvas) else { return }
        Task { @MainActor in
            do { _ = try await command.perform(choose: { await NativeAssetImportPanel.choose(language: language) }) }
            catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
    }
    private func captureLibraryImport(forCanvas: Bool) -> WorkbenchAssetImportCommand? {
        let owner = forCanvas ? canvasModel : quickModel
        let session = owner.projectSession, epoch = owner.projectSession.navigationEpoch
        let store = session.currentStore, instance = owner.manifest?.effectiveInstanceID
        let controller = forCanvas ? session.workflow : nil
        let originalQuick = quick
        guard let store, instance != nil, !owner.isChangingProject,
              !forCanvas || controller?.canEditCanvas == true else { return nil }
        let current: @MainActor () -> Bool = {
            let displayed = forCanvas ? canvasModel : quickModel
            return (entry == .workflow) == forCanvas && displayed === owner && session.currentStore === store
                && owner.manifest?.effectiveInstanceID == instance && session.navigationEpoch == epoch && !owner.isChangingProject
                && (forCanvas ? session.workflow === controller && controller?.canEditCanvas == true : quick === originalQuick)
        }
        return WorkbenchAssetImportCommand(store: store, controller: controller,
            staleMessage: layoutText(language, "staleImport"), staleCode: "layoutInteraction.staleImport", isCurrent: current,
            didImport: { await refreshLibrary(checkModels: false) })
    }

    private func beginAddingLibraryEntry(_ value: SharedLibraryBrowserEntry, at point: CGPoint) {
        let owner = canvasModel.projectSession
        let intent = navigationIntent, wasLibraryVisible = libraryVisible
        guard let controller = owner.workflow else {
            // Opening is presentation only. A second explicit Add captures the now visible target.
            Task { await owner.openWorkflow(); if canvasModel.projectSession === owner, navigationIntent == intent, libraryVisible == wasLibraryVisible { navigate(to: .workflow) } }
            issueValue = WorkflowIssue(t("openWorkflowBeforeAdd"), code: "refinement.shell.openWorkflowBeforeAdd")
            return
        }
        guard let scope = controller.canvasInsertionTarget() else { return }
        Task { await addLibraryEntry(value, at: point, owner: owner, controller: controller, scope: scope, navigationIntent: intent, wasLibraryVisible: wasLibraryVisible) }
    }
    private func addLibraryEntry(_ value: SharedLibraryBrowserEntry, at point: CGPoint,
                                 owner: ProjectSession, controller: WorkflowController, scope: WorkflowCanvasInsertionTarget, navigationIntent intent: UUID, wasLibraryVisible: Bool) async {
        guard canvasModel.projectSession === owner, owner.workflow === controller, controller.isCurrent(scope) else { return }
        do {
            if let source = value.collectionSource, let libraryOwner = controller.assetLibraryOwner {
                try libraryTagValidation(value)()
                try await controller.insertLibrarySources([source], owner: libraryOwner, target: scope, x: point.x, y: point.y)
                if canvasModel.projectSession === owner, owner.workflow === controller, navigationIntent == intent, libraryVisible == wasLibraryVisible { libraryVisible = false; navigate(to: .workflow) }
                return
            }
            switch value.selection {
            case .operation(let id, let modelID): controller.addNode(operationID: id, modelID: modelID, x: point.x, y: point.y)
            case .tool(let reference):
                guard let tool = controller.tools.first(where: { $0.id == reference.id && $0.version == reference.version && (try? WorkflowPlanCompiler.digest($0)) == reference.digest }) else { throw WorkflowIssue("工具不属于当前项目的固定版本。", code: "consistency.ownedIssue.e12") }
                controller.addTool(tool, x: point.x, y: point.y)
            case .asset, .assetInstance:
                guard let identity = assetIdentity(value.selection) else { throw WorkflowIssue("素材身份无效。", code: "consistency.ownedIssue.e13") }
                let source = try await store(for: identity.0, instanceID: identity.1)
                let ref = try await source.pinWorkflowAsset(identity.2)
                let copied = try await copiedReference(ref, from: source, to: controller.services.store)
                guard canvasModel.projectSession === owner, owner.workflow === controller else { throw WorkflowIssue("目标项目已改变。", code: "consistency.ownedIssue.e14") }
                try await controller.insertQuickResult(copied, target: scope, x: point.x, y: point.y)
            case .unavailable(let reason): throw WorkflowIssue(reason, code: "baseline02.library.ready.unavailable")
            }
            try await controller.saveExplicitEdits()
            if canvasModel.projectSession === owner, owner.workflow === controller, navigationIntent == intent, libraryVisible == wasLibraryVisible { libraryVisible = false; navigate(to: .workflow) }
        } catch { issueValue = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
    }
    private func copiedReference(_ reference: WorkflowAssetReference, from source: ProjectStore, to destination: ProjectStore) async throws -> WorkflowAssetReference {
        if destination === source { return reference }
        return try await destination.copyWorkflowAsset(reference, from: source)
    }
    private func copiedDatum(_ value: WorkflowDatum, from source: ProjectStore, to destination: ProjectStore) async throws -> WorkflowDatum {
        try value.validate()
        var copies: [WorkflowAssetReference: WorkflowAssetReference] = [:]
        for ref in value.assetReferences where copies[ref] == nil {
            copies[ref] = try await copiedReference(ref, from: source, to: destination)
        }
        func replace(_ datum: WorkflowDatum) throws -> WorkflowDatum {
            switch datum {
            case .asset(let ref):
                guard let copy = copies[ref] else { throw WorkflowIssue("缺少已复制的素材引用。", code: "consistency.ownedIssue.e15") }
                return .asset(copy)
            case .record(let schema, let fields): return .record(schema: schema, fields: try fields.mapValues(replace))
            case .list(let element, let items): return .list(element: element, items: try items.map { .init(id: $0.id, value: try replace($0.value)) })
            case .result(var result): result.value = try result.value.map(replace); return .result(result)
            default: return datum
            }
        }
        return try replace(value)
    }
    private func acceptSharedAssetDrop(_ projectID: UUID, _ instanceID: UUID?, _ assetID: UUID,
                                       _ point: CGPoint, _ target: WorkflowCanvasInsertionTarget) -> Bool {
        guard let controller = canvasModel.projectSession.workflow, controller.isCurrent(target),
              let resolved = SharedLibraryProjection.resolvedInstanceID(projectID: projectID,
                  instanceID: instanceID, projects: projects),
              projects.contains(where: { $0.effectiveInstanceID == resolved && $0.assets.contains(where: { $0.id == assetID }) }) else { return false }
        let owner = canvasModel.projectSession
        Task {
            do {
                let source = try await store(for: projectID, instanceID: resolved)
                let ref = try await source.pinWorkflowAsset(assetID)
                let copied = try await copiedReference(ref, from: source, to: controller.services.store)
                guard owner.workflow === controller, controller.isCurrent(target) else { throw WorkflowIssue("拖放期间目标已改变，未插入其他流程。", code: "consistency.ownedIssue.e16") }
                try await controller.insertQuickResult(copied, target: target, x: point.x, y: point.y)
            } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
        return true
    }
    private func sendToCanvas(_ perform: @escaping @MainActor (ProjectStore) async -> Void) {
        let target = canvasModel, intent = navigationIntent, source = quick.store
        guard let destination = target.projectSession.currentStore else { return }
        Task { @MainActor in
            guard !Task.isCancelled, canvasModel === target, navigationIntent == intent,
                  quick.store === source, target.projectSession.currentStore === destination else { return }
            await perform(source)
        }
    }
    private func settingsToCanvas(_ draft: QuickDraft, from source: ProjectStore) async {
        let target = canvasModel, intent = navigationIntent
        guard let destination = target.projectSession.currentStore, quick.store === source else { return }
        await target.projectSession.openWorkflow()
        guard canvasModel === target, navigationIntent == intent, target.projectSession.currentStore === destination,
              quick.store === source, let controller = target.projectSession.workflow, controller.services.store === destination else { return }
        guard let scope = controller.canvasInsertionTarget() else { issueValue = WorkflowIssue("Workflow is not editable.", code: "workflow.failure.notEditable"); return }
        do {
            var copy = draft
            for (port, value) in copy.inputs {
                guard let datum = value.datum else { throw WorkflowIssue("请先选择单项输入，不能隐式复制候选集合。", code: "consistency.ownedIssue.e17") }
                copy.inputs[port] = .data(try await copiedDatum(datum, from: source, to: controller.services.store))
            }
            guard canvasModel === target, navigationIntent == intent, quick.store === source, target.projectSession.workflow === controller else { throw WorkflowIssue("目标项目已改变，未放入其他流程。", code: "consistency.ownedIssue.e18") }
            try await controller.insertQuickSettings(copy, target: scope)
            if navigationIntent == intent, canvasModel === target, target.projectSession.workflow === controller { navigate(to: .workflow) }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
    // Chat excerpts have no Quick run. Collect them before using the common
    // handoff, including temporary excerpts already retained by explicit action.
    private func resultToCanvas(_ ref: WorkflowAssetReference, from source: ProjectStore) async {
        let target = canvasModel, intent = navigationIntent, original = chat, session = chat?.selectedSession?.id
        let owner = target.projectSession
        guard let destination = owner.currentStore, let manifest = owner.manifest,
              quick.store === source || (usesTemporaryChat && automaticQuickModel.projectSession.currentStore === source) else { return }
        func current() -> Bool {
            !Task.isCancelled && entry == .quick && quick.category == .text && quick.textPresentation == .chat &&
                canvasModel === target && navigationIntent == intent &&
                chat === original && chat?.selectedSession?.id == session &&
                owner.currentStore === destination && owner.canEditLibraryMetadata &&
                (quick.store === source || (usesTemporaryChat && automaticQuickModel.projectSession.currentStore === source))
        }
        guard current() else { return }
        // Start owning the transfer before the first suspension. Switching
        // away and back during collection must also invalidate this action.
        chatCanvasTransfer?.cancel()
        let transfer = Task { @MainActor in
            guard current() else { return }
            let origin = await source.snapshot()
            guard current() else { return }
            await owner.openWorkflow()
            guard current() else { return }
            guard let controller = owner.workflow else { issueValue = owner.workflowOpenIssue; return }
            if controller.assetCollection == nil { await controller.initializeAssetCollection() }
            guard current(), controller === owner.workflow, !controller.isRunning else { return }
            let receipt = await controller.collectResult(.init(instanceID: manifest.effectiveInstanceID, name: manifest.name,
                sourceInstanceID: origin.effectiveInstanceID, source: ref), from: source, isCurrent: current)
            guard current() else { return }
            switch receipt {
            case .saved(_, let saved, _):
                await continueOnCanvas(.init(reference: saved, source: source, controller: controller,
                                             current: current, dismiss: {}))
            case .failed(_, let issue, _): issueValue = issue
            case .cancelled: break
            }
        }
        chatCanvasTransfer = transfer
        await withTaskCancellationHandler { await transfer.value } onCancel: { transfer.cancel() }
        if chatCanvasTransfer == transfer { chatCanvasTransfer = nil }
    }

    private func continueOnCanvas(_ request: QuickCanvasRequest) async {
        let c = request.controller, intent = navigationIntent
        func current() -> Bool {
            request.current() && entry == .quick && navigationIntent == intent && !Task.isCancelled &&
                canvasModel.projectSession.workflow === c && !c.isRunning
        }
        guard current() else { return }
        guard let scope = c.canvasInsertionTarget() else {
            issueValue = WorkflowIssue("Workflow is not editable.", code: "workflow.failure.notEditable"); return
        }
        let old = Set(c.graphs.map(\.id))
        var fallback: QuickCanvasResult?
        do {
            let result = try await QuickCanvasResult.insert(create: {
                try await c.addCollectedQuickWorkflow(for: request.reference, from: request.source,
                                                       target: scope, isCurrent: current)
            }, insertAsset: { reason in
                guard current(), c.isCurrent(scope) else { throw QuickRecipeFailure.targetChanged }
                fallback = reason
                try await c.insertQuickResult(request.reference, target: scope)
            })
            guard current(), let graph = c.graph else { return }
            if case .recipe(let id) = result, id != graph.id { return }
            if fallback != nil && c.selectedNode?.assetReference != request.reference { return }
            request.dismiss()
            navigate(to: .workflow)
            showContinuation(c, graph: graph.id, result: result, node: fallback == nil ? nil : c.selectedNodeID)
        } catch is CancellationError { return }
        catch QuickRecipeFailure.targetChanged { return }
        catch {
            guard current() else { return }
            let failure = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
            guard c.hasSaveFailure, let graph = c.graph,
                  fallback == nil ? !old.contains(graph.id) : c.selectedNode?.assetReference == request.reference else {
                issueValue = failure; return
            }
            request.dismiss()
            navigate(to: .workflow)
            showContinuation(c, graph: graph.id, result: fallback ?? .recipe(graph.id),
                             node: fallback == nil ? nil : c.selectedNodeID, failure: failure)
        }
    }

    private func showContinuation(_ c: WorkflowController, graph: UUID, result: QuickCanvasResult,
                                  node: UUID?, failure: WorkflowIssue? = nil) {
        recipeNotice = .init(owner: ObjectIdentifier(c), graph: graph, result: result, node: node, failure: failure, action: {
            guard entry == .workflow, canvasModel.projectSession.workflow === c,
                  let value = c.graph, value.id == graph, !c.isRunning, !c.isSaving else { return }
            if failure != nil {
                Task { @MainActor in
                    guard canvasModel.projectSession.workflow === c, c.graph?.id == graph, !c.isSaving, !c.isRunning else { return }
                    let nextError: WorkflowIssue?
                    do { try await c.saveExplicitEdits(); nextError = nil }
                    catch { nextError = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
                    guard entry == .workflow, canvasModel.projectSession.workflow === c, c.graph?.id == graph else { return }
                    showContinuation(c, graph: graph, result: result, node: node, failure: nextError)
                }
            } else if let node, value.nodes.contains(where: { $0.id == node }), let scope = c.canvasInsertionTarget() {
                let center = WorkflowGraphGeometry(graph: value).rawPosition(node)
                nextInsertion = (scope, CGPoint(x: center.x + WorkflowCanvasLayoutPolicy.nodeWidth + 40, y: center.y))
                recipeNotice = nil
                openLibrary(.nodes, forCanvas: true)
            }
        }, close: { recipeNotice = nil })
    }
    private func valueToCanvas(_ value: WorkflowDatum, from source: ProjectStore) async {
        let target = canvasModel, intent = navigationIntent
        guard let destination = target.projectSession.currentStore, quick.store === source else { return }
        await target.projectSession.openWorkflow()
        guard !Task.isCancelled else { return }
        guard canvasModel === target, navigationIntent == intent, target.projectSession.currentStore === destination,
              quick.store === source, let controller = target.projectSession.workflow, controller.services.store === destination else { return }
        guard let scope = controller.canvasInsertionTarget() else { issueValue = WorkflowIssue("Workflow is not editable.", code: "workflow.failure.notEditable"); return }
        do {
            try Task.checkCancellation()
            let copy = try await copiedDatum(value, from: source, to: controller.services.store)
            try Task.checkCancellation()
            guard canvasModel === target, navigationIntent == intent, quick.store === source, target.projectSession.workflow === controller else { throw WorkflowIssue("目标项目已改变。", code: "consistency.ownedIssue.e14") }
            try await controller.insertQuickValue(copy, target: scope)
            try Task.checkCancellation()
            if navigationIntent == intent, canvasModel === target, target.projectSession.workflow === controller { navigate(to: .workflow) }
        } catch { issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
}

/// Preserve display names, including dotted version labels. Only avoid adding
/// a format suffix that is already present (or has an equivalent UTType).
func suggestedExternalCopyName(_ name: String, suffix: String) -> String {
    let existing = (name as NSString).pathExtension
    if existing.caseInsensitiveCompare(suffix) == .orderedSame { return name }
    if let current = UTType(filenameExtension: existing), let expected = UTType(filenameExtension: suffix),
       current == expected { return name }
    return name + "." + suffix
}

/// The same captured commands feed the internal menu and component checks.
@MainActor @WorkbenchMenuBuilder
func quickTextWorkspaceRows(presentation: QuickTextPresentation, temporary: Bool,
    language: UILanguageStore?, enabled: Bool, current: @escaping () -> Bool,
    importConversation: WorkbenchGenerationCommand? = nil, temporaryAction: @escaping () -> Void, switchAction: @escaping () -> Void) -> WorkbenchMenuRows {
    if presentation == .chat {
        WorkbenchMenuAction(workflowText(language, temporary ? "quick.textWorkspace.endTemporary" : "quick.textWorkspace.newTemporary"), id: "chat-temporary-toggle") {
            guard current() else { return }; temporaryAction()
        }.disabled(!enabled).validation(current)
        if let importConversation {
            WorkbenchMenuAction(importConversation.title, id: "chat-import-conversation") {
                guard current() else { return }
                importConversation.action()
            }.disabled(!enabled || !importConversation.isEnabled).validation(current)
        }
        WorkbenchMenuDivider()
    }
    WorkbenchMenuAction(workflowText(language, presentation == .chat ? "quick.textWorkspace.toSingle" : "quick.textWorkspace.toChat"), id: "text-presentation-switch") {
        guard current() else { return }; switchAction()
    }.disabled(!enabled).validation(current)
}
