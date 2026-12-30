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

/// Two peers share real services and assets; navigation does not own inference.
public struct DualWorkbenchView: View {
    public typealias Entry = WorkbenchEntry
    let model: WorkbenchModel
    let automaticQuickModel: WorkbenchModel
    let automaticQuick: QuickGenerationController
    let automaticWorkspace: Bool
    var projectOwners: [ProjectSession] {
        model.projectSession === automaticQuickModel.projectSession ? [model.projectSession] : [model.projectSession, automaticQuickModel.projectSession]
    }
    @State var quickPreviewSelections: [String: [QuickCategory: WorkflowAssetReference]] = [:]
    var useProjectQuick: Bool {
        get { model.usesProjectQuick }
        nonmutating set { model.usesProjectQuick = newValue }
    }
    @State var pickerState = SharedLibraryBrowserState()
    @State var modelPickerCategory: QuickCategory?
    @State var quickSelectionToken = UUID()
    @State var canvasTransferToken = UUID()
    private var quickUsesTemporaryChat: Bool { quick.category == .text && quick.textPresentation == .chat && automaticQuickModel.temporaryChatModel != nil }
    var usesTemporaryChat: Bool { entry == .quick && quickUsesTemporaryChat }
    private var chatModel: WorkbenchModel { quickUsesTemporaryChat ? (automaticQuickModel.temporaryChatModel ?? quickModel) : quickModel }
    var selectionModel: WorkbenchModel { usesTemporaryChat ? chatModel : quickModel }
    var chat: ChatController? { chatModel.projectSession.chat }
    @State var temporaryChatChanging = false
    func captureChatReading() {
        guard entry == .quick, quick.category == .text, quick.textPresentation == .chat,
              let chat else { return }
        chatModel.readingState(for: chat).capture(chat)
    }
    func changeTemporaryChat() {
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
    var quick: QuickGenerationController {
        useProjectQuick ? (model.projectSession.projectQuick ?? automaticQuick) : automaticQuick
    }
    var quickModel: WorkbenchModel {
        useProjectQuick && model.projectSession.projectQuick != nil ? model : automaticQuickModel
    }
    var quickOwnerIsChanging: Bool {
        quickModel.projectSession.isChangingProject || (useProjectQuick && model.projectSession.isChangingProject)
    }
    let library: ModelLibraryModel
    let nodeTags: ModelNodeTagStore
    let metadata: SharedLibraryStore?
    let metadataIssue: DIssue?
    @State var cachedProjects: [ProjectManifest] = []
    var projects: [ProjectManifest] {
        SharedLibraryProjection.currentProjects([automaticQuickModel.manifest, model.manifest].compactMap { $0 },
                                                cached: cachedProjects)
    }
    @State var libraryMetadata: [String: ProjectAssetMetadataSnapshot] = [:]
    @State var libraryRefreshGeneration = UUID()
    @State var fullLibraryState = SharedLibraryBrowserState()
    @State var canvasLibraryStates: [WorkflowCanvasLibraryMode:SharedLibraryBrowserState] =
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
    @State var compactLibraryState = SharedLibraryBrowserState()
    @State var previewAsset: LibraryAssetPreview?
    struct FilesRoute: Identifiable {
        let store: ProjectStore
        let instanceID: UUID
        let assetID: UUID?
        var id: String { instanceID.uuidString + (assetID?.uuidString ?? "project") }
    }
    @State var filesRoute: FilesRoute?
    @State var pendingFilesRoute: FilesRoute?
    enum LibraryDestination { case asset(LibraryAssetPreview), info(SharedLibraryBrowserEntry), models, modelSelection(@MainActor () -> Void) }
    @State var pendingLibraryDestination: LibraryDestination?
    @State var returnToLibrary = false
    @State var libraryInfo: SharedLibraryBrowserEntry?
    struct LibraryAssetPreview: Identifiable {
        let store: ProjectStore
        let reference: WorkflowAssetReference
        let chatTarget: ChatController?
        let chatSessionID: UUID?
        let chatChoice: ChatProjectAttachmentChoice?
        var id: WorkflowAssetReference { reference }
    }
    @State private var quickLibraryProjection = SharedLibraryProjectionCache()
    @State private var canvasLibraryProjection = SharedLibraryProjectionCache()
    func libraryOwner(forCanvas: Bool) -> WorkbenchModel { forCanvas ? canvasModel : selectionModel }
    func libraryProjection(forCanvas: Bool) -> SharedLibraryProjectionCache {
        forCanvas ? canvasLibraryProjection : quickLibraryProjection
    }
    func libraryEntries(forCanvas: Bool) -> [SharedLibraryBrowserEntry] {
        let owner = libraryOwner(forCanvas: forCanvas).projectSession
        return libraryProjection(forCanvas: forCanvas).entries(models: owner.explicitModelChoices,
            readiness: owner.explicitModelReadiness,
            tools: canvasModel.projectSession.workflow?.tools ?? [], projects: projects, language: language, metadata: libraryMetadata, tags: nodeTags)
    }

    @State var commandScope = WorkbenchCommandScope()
    @State private var windowFullScreen = false
    @State var sidebarState = WorkbenchSidebarState()
    @Environment(\.isEnabled) var controlsEnabled
    struct PendingPicture {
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
    @State var pictureCheck: UUID?
    // The transfer owns this visit, even if the picker is cancelled or a
    // download needs an explicit return. Do not race a second automatic bind.
    @State var pictureVisit: ObjectIdentifier?
    @State var pictureSubmitted = false
    @State var pendingPicture: PendingPicture?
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

    func matchesSource(_ pending: PendingPicture) -> Bool {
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

    func applyPicturePrompt() {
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
                    if !commit() { throw DIssue(t("targetChanged"), code: "refinement.shell.targetChanged") }
                } catch {
                    self.pendingPicture = nil
                    issueValue = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed")
                }
            }
            return
        }
        self.pendingPicture = nil
        if let original = pendingPicture.originals.first(where: { $0.id == draft.id }), original != draft {
            issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged")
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
    var entry: Entry { model.workbenchEntry }
    #if DEBUG
    private var testNavigationObserver: ((@escaping (Entry) -> Void) -> Void)?
    func testingInitialEntry(_ mode: Entry, observeNavigation: ((@escaping (Entry) -> Void) -> Void)? = nil) -> Self {
        var view = self
        model.workbenchEntry = mode
        view.testNavigationObserver = observeNavigation
        return view
    }
    #endif
    var navigationIntent: UUID { model.navigationIntent }
    @State var previewNavigationRequest = UUID()
    @State var libraryVisible = false
    @State private var expandedLibraryMode: WorkflowCanvasLibraryMode? = .nodes
    @State private var expandedLibraryForCanvas = false
    @State var expandedContainerNavigation: WorkflowContainerNavigation?
    @State private var expandedLibraryContext: WorkflowLibraryContext?
    @State private var clearExpandedContext: () -> Void = {}
    func workspaceDisplayName(_ owner: WorkbenchModel) -> String {
        if automaticWorkspace && owner === automaticQuickModel { return CommonText.quickGeneration.text(language) }
        if owner === automaticQuickModel.temporaryChatModel { return t("temporary") }
        return owner.manifest?.name ?? t("workspace")
    }
    var quickImportTitle: String { automaticWorkspace && quickModel === automaticQuickModel ? layoutText(language, "independent") : (quickModel.manifest?.name ?? "—") }
    var displayedOwner: WorkbenchModel { entry == .workflow ? canvasModel : chatModel }
    var displayedTitle: String {
        if usesTemporaryChat { return layoutText(language, "temporary") }
        return model.manifest?.name ?? layoutText(language, "independent")
    }
    private var expandedLibraryNavigation: WorkflowContainerNavigation? {
        guard expandedLibraryForCanvas, let navigation = expandedContainerNavigation else { return nil }
        return .init(reveal: { context in expandedLibraryContext = context }, source: { call in
            libraryVisible = false; navigation.source(call)
        })
    }
    func openLibrary(_ mode: WorkflowCanvasLibraryMode?, forCanvas: Bool, context: WorkflowLibraryContext? = nil, clearContext: @escaping () -> Void = {}) {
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

    var pendingSettingsOperation: String? {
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

    func pickerReason(_ entry: SharedLibraryBrowserEntry) -> String? {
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

    func openModelChoices(_ category: QuickCategory) {
        expandedLibraryMode = .nodes; expandedLibraryForCanvas = false; expandedLibraryContext = nil; clearExpandedContext = {}
        pickerState = SharedLibraryBrowserState()
        pickerState.modelPathMigrated = true
        pickerState.modelModality = CreatorMode(rawValue: category.rawValue)
        modelPickerCategory = category; libraryVisible = true
    }

    func pickerDemand(in snapshot: ModelLibrarySnapshot) -> Set<String> {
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
    @State var projectsVisible = false
    @State var languageVisible = false
    @State var settingsVisible = false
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
    @State var issueValue: DIssue? { didSet { issueArguments = issueValue?.arguments ?? [:] } }
    @State var issueArguments: [String: String] = [:]
    var issue: String? {
        get { issueValue?.reason }
        nonmutating set { issueValue = newValue.map { DIssue($0, code: "workflow.stepStatus.failed") } }
    }
    @State var failedAssetRoute: FilesRoute?
    @Environment(\.dLanguageStore) var language
    var canvasModel: WorkbenchModel { model.manifest == nil ? automaticQuickModel : model }
    private var installationStates: [String] {
        library.installationStates
    }
    var quickModelIdentity: String? {
        if quick.category == .text, quick.textPresentation == .chat {
            return chat?.selectedSession?.configuration?.parameters["modelID"]?.string
        }
        return quick.draft?.node.parameters["modelID"]?.string
    }
    var graphModelIdentities: Set<String> {
        canvasModel.projectSession.openGraphModelIdentities
    }
    @State var featureHelp = WorkbenchHelpStore()
    @State var noticesVisible = false
    public init(model: WorkbenchModel, quickModel: WorkbenchModel, quick: QuickGenerationController,
                library: ModelLibraryModel, nodeTags: ModelNodeTagStore, metadata: SharedLibraryStore?, metadataIssue: DIssue? = nil, settingsRequest: Binding<UUID?> = .constant(nil), windowHasSheet: Bool = false, automaticWorkspace: Bool = true) {
        self._settingsRequest = settingsRequest
        self.windowHasSheet = windowHasSheet
        self.automaticWorkspace = automaticWorkspace
        self.model = model; self.automaticQuickModel = quickModel; self.automaticQuick = quick; self.library = library; self.nodeTags = nodeTags; self.metadata = metadata; self.metadataIssue = metadataIssue
    }
    func t(_ key: String) -> String { workflowText(language, "refinement.shell." + key) }
    var canPresentSettings: Bool {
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
                    issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return
                }
                filesRoute = route
            } else {
                guard context.owner.projectSession.currentStore == nil else { issueValue = DIssue(t("targetChanged"), code: "refinement.shell.targetChanged"); return }
                projectsVisible = true
            }
        }
    }

    func navigate(to destination: Entry) {
        guard destination != entry else { return }
        captureChatReading(); model.beginNavigationIntent()
        model.workbenchEntry = destination
    }
    func presentQuickModelSelection(expectedIdentity: String? = nil, operation requested: String? = nil, preservingConfiguration: Bool = false) {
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
                    throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                }
                var commit: (@MainActor () -> Bool)?
                let choice = try await owner.selectWorkflowInstallation(id: id) { choice in
                    guard current(), expectedIdentity == nil || choice.id == expectedIdentity else {
                        throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                    }
                    guard let operation = route(choice),
                          !temporary || owner.supportsQuick(operationID: operation, identity: choice.id,
                                                             category: .text, conversation: true) else { throw DIssue(library.managementText("noRoute", "此配置没有可用的共享操作。"), code: "modelManagement.noRoute") }
                    if !preservingConfiguration, !temporary {
                        commit = try prepareQuickSelection(controller, operation: operation, identity: choice.id, installation: id)
                    }
                }
                guard current(), owner.workflowInstallationID(for: choice.id) == id else {
                    throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                }
                guard let operation = route(choice) else { throw DIssue(library.managementText("noRoute", "此配置没有可用的共享操作。"), code: "modelManagement.noRoute") }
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
                      let kind = WorkflowModelKind(rawValue: String(prefix)) else { throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                let choice = WorkflowModelChoice(id: item.identity, kind: kind, displayName: item.title)
                guard let operation = route(choice) else { throw DIssue(library.managementText("noRoute", "此配置没有可用的共享操作。"), code: "modelManagement.noRoute") }
                if !preservingConfiguration { try selectModel(operation: operation, identity: choice.id); navigate(to: .quick) }
                else if controller.category == .image, pendingPicture != nil { applyPicturePrompt() }
                returnToLibrary = false; library.isPresented = false
                await refreshLibrary(checkModels: false)
            } catch { library.report(error, context: library.managementText("operationFailed")) }
        }
    }

    @State var chatCanvasTransfer: Task<Void, Never>?
    @State var recipeNotice: QuickCanvasNotice?
    @State var nextInsertion: (target: WorkflowCanvasInsertionTarget, point: CGPoint)?
    @State var savedTicket: UUID?
    @State var showingRecovery = false
    @State var recoveryTicket = UUID()
    @State var recoveryFailure: DIssue?
    @State var recoveryInstance: UUID?

    @State private var navigationSource = WorkflowNavigationSource()
    private let navigationModeWidth: CGFloat = WorkbenchDesign.Shell.modeGroupWidth
    private let navigationTop = WorkbenchDesign.Shell.stripTop
    @State private var windowControlSize = CGSize(width: 80, height: 32)
    @Environment(\.accessibilityReduceMotion) private var reduceShellMotion
    @Environment(\.colorScheme) private var shellScheme
    var shellPalette: WorkbenchPalette {
        automaticQuickModel.chatDisplaySettings.preferences.resolvedAppearance.palette(for: shellScheme)
    }
    @State var assetNavigationTarget = WorkflowAssetDragButton.Target()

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
                                        onRetainTemporary: { [intent = navigationIntent, project = canvasModel.projectSession.currentStore, target = automaticQuickModel.projectSession.currentStore] reference, useInWorkflow, activity in
                                            let session = chat.state.selectedSessionID
                                            guard let destination = automaticQuickModel.projectSession.currentStore else { throw DIssue(code: "consistency.ownedIssue.e0") }
                                            let saved: WorkflowAssetReference
                                            if reference.kind == .text {
                                                saved = try await chat.retainTemporaryText(reference, in: destination, admittedActivity: activity)
                                            } else {
                                                guard !useInWorkflow, self.chat === chat, navigationIntent == intent, target === destination else {
                                                    throw DIssue(code: "chat.error.sessionChangedBeforeRun")
                                                }
                                                saved = try await chat.retainTemporaryMedia(reference, in: destination, admittedActivity: activity)
                                            }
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
                                                      case .asset(let source)? = fields["source"] else { throw DIssue(code: "consistency.ownedIssue.e1") }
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
                        throw DIssue(code: "consistency.ownedIssue.e3")
                    }
                    let primary = model.projectSession
                    let quickOwner = automaticQuickModel.projectSession
                    let primaryMatches = primary.currentStore === captured && primary.manifest?.effectiveInstanceID == instanceID
                    let quickMatches = quickOwner.currentStore === captured && quickOwner.manifest?.effectiveInstanceID == instanceID
                    guard primaryMatches || quickMatches else { throw DIssue(code: "consistency.ownedIssue.e3") }
                    if primaryMatches { try await primary.saveWorkflowForBackup(store: captured, instanceID: instanceID) }
                    if quickOwner !== primary && quickMatches {
                        try await quickOwner.saveWorkflowForBackup(store: captured, instanceID: instanceID)
                    }
                    try Task.checkCancellation()
                    guard (primary.currentStore === captured && primary.manifest?.effectiveInstanceID == instanceID) ||
                          (quickOwner.currentStore === captured && quickOwner.manifest?.effectiveInstanceID == instanceID) else {
                        throw DIssue(code: "consistency.ownedIssue.e3")
                    }
                    if automaticQuick.store === captured && automaticQuick.isLoaded { try await automaticQuick.flush() }
                    try Task.checkCancellation()
                    guard (primary.currentStore === captured && primary.manifest?.effectiveInstanceID == instanceID) ||
                          (quickOwner.currentStore === captured && quickOwner.manifest?.effectiveInstanceID == instanceID) else {
                        throw DIssue(code: "consistency.ownedIssue.e3")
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
                    return DIssue(model.errorMessage ?? "Restored project could not be opened.",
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
                WorkbenchMultilineField(text: Binding(get: { pictureConfirmation?.text ?? "" },
                    set: { pictureConfirmation?.text = $0 }), identifier: "chat-transfer-editor", label: workflowText(language, "chat.transfer.imageTitle"))
                    .frame(minHeight: 70, idealHeight: max(70, PicturePrompt.height(pictureConfirmation?.text ?? "") - 206))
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
