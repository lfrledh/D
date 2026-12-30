import DInference
import CryptoKit
import Foundation
import Observation

/// A transient projection for just the active bubble. Excluded from ChatState and autosaves.
@MainActor @Observable public final class ChatThoughtPreview {
    public fileprivate(set) var text = ""
    public var isExpanded = true
    fileprivate private(set) var hasAnswer = false

    fileprivate func observeAnswer(_ text: String) {
        guard !hasAnswer, WorkflowEventCollector.hasVisibleText(text) else { return }
        hasAnswer = true
        isExpanded = false
    }

    public static func visibleReasoning(_ value: String?) -> String? {
        guard let value, WorkflowEventCollector.hasVisibleText(value) else { return nil }
        return value
    }
}

@MainActor @Observable public final class ChatController {
    public private(set) var thoughtPreview = ChatThoughtPreview()
    // Invalidate even on streaming updates or a save advancing the revision.
    @ObservationIgnored var promptBudget: (sessionID: UUID, revision: UInt64, otherBytes: Int)?
    @ObservationIgnored var configurationBudget: (sessionID: UUID, revision: UInt64, otherBytes: Int)?
    public internal(set) var state = ChatState() {
        didSet {
            promptBudget = nil; configurationBudget = nil
            mediaPolicy.reconcile(from: oldValue, to: state)
        }
    }
    public private(set) var isLoaded = false
    public private(set) var canRestartUnreadableChat = false
    public private(set) var preservedChatFilename: String?
    private var restartingChat = false
    public private(set) var isRunning = false
    public private(set) var phase = "" // Raw diagnostic only. UI uses displayPhase.
    private var showingReasoning = false
    private var executionPhase: ChatGenerationPhase = .preparing
    public var displayPhase: ChatGenerationPhase {
        executionPhase.showingReasoning(showingReasoning && isRunning && !isCancelling)
    }
    public private(set) var error: String? { didSet { errorCode = nil; errorArguments = nil } }
    public private(set) var errorCode: String?
    public private(set) var errorArguments: [String: String]?
    public private(set) var saveIssue: String? { didSet { saveIssueCode = nil; saveIssueArguments = nil } }
    public private(set) var saveIssueCode: String?
    public private(set) var saveIssueArguments: [String: String]?
    public private(set) var activeSessionID: UUID?
    public private(set) var activeAttemptID: UUID?
    public private(set) var pendingSaveAttemptID: UUID?
    public private(set) var mediaRunID: UUID?
    @ObservationIgnored private var mediaRetry: (owner: UUID, call: WorkflowExecutionContext, service: WorkflowServices)?
    /// Delivered only after this live attempt's terminal record is durable. Loading history is silent.
    @ObservationIgnored public var onPersistedTerminal: @MainActor (ChatAttempt) -> Void = { _ in }
    @ObservationIgnored private var pendingTerminalNotices = Set<UUID>()

    /// Presentation only: the existing exact pending terminal set includes record-
    /// save failures after asset publication, not just pending asset publication.
    public func hasUnsavedResult(_ attemptID: UUID) -> Bool {
        pendingSaveAttemptID == attemptID || (saveIssue != nil && pendingTerminalNotices.contains(attemptID))
    }

    private func announcePersistedTerminals(_ snapshot: ChatState) {
        for attempt in snapshot.sessions.flatMap(\.attempts) where pendingTerminalNotices.contains(attempt.id) {
            guard attempt.status != .running, attempt.status != .saving, pendingSaveAttemptID != attempt.id else { continue }
            pendingTerminalNotices.remove(attempt.id)
            onPersistedTerminal(attempt)
        }
    }

    var inMemoryDefaultSystemPrompt = ""
    public var defaultSystemPrompt: String {
        settings?.string(forKey: "D.Chat.NewSessionSystemPrompt.v1") ?? inMemoryDefaultSystemPrompt
    }
    @ObservationIgnored let settings: UserDefaults?
    let thinkingPreference: ChatThinkingPreference
    @ObservationIgnored let personalMemoryProvider: @MainActor () -> ChatController?
    public let ownsPersonalMemory: Bool
    public let isTemporary: Bool
    public private(set) var isDiscarding = false
    @ObservationIgnored private var externalActivities = Set<UUID>()
    /// UI imports/exports join the same close boundary; late panels cannot admit work.
    public func beginExternalActivity() throws -> UUID {
        try requireLoaded(); guard !isDiscarding, allowsSubmission() else { throw DIssue(code: "chat.error.sessionClosing") }
        let id = UUID(); externalActivities.insert(id); return id
    }
    func hasExternalActivity(_ token: UUID) -> Bool { externalActivities.contains(token) }
    public func endExternalActivity(_ id: UUID) { externalActivities.remove(id) }
    public func discardTemporary() async throws {
        guard isTemporary else { throw DIssue(code: "chat.error.discardTemporaryOnly") }
        isDiscarding = true
        thoughtPreview.text = ""
        await cancelAll()
        while isBusy { try await Task.sleep(for: .milliseconds(50)) }
        debounce?.cancel(); debounce = nil
        _ = try? await writeTail?.value
        // Discard is an explicit user decision, unlike ordinary close/save retry.
        services = nil; assistanceServices = nil; rerankServices = nil
        pendingSaveAttemptID = nil; pendingAssistanceSaveID = nil; pendingKnowledgeRerankSaveID = nil
        isLoaded = false
    }
    public func retainTemporaryText(_ reference: WorkflowAssetReference, in destination: ProjectStore, admittedActivity: UUID? = nil) async throws -> WorkflowAssetReference {
        guard isTemporary, reference.kind == .text, destination !== store else { throw DIssue(code: "chat.error.independentSaveLocation") }
        let activity: UUID
        if let admittedActivity {
            guard externalActivities.contains(admittedActivity) else { throw DIssue(code: "chat.error.saveOperationEnded") }
            activity = admittedActivity
        } else { activity = try beginExternalActivity() }
        defer { if admittedActivity == nil { endExternalActivity(activity) } }
        try Task.checkCancellation()
        let data = try await store.selectedTemporaryText(reference)
        try Task.checkCancellation()
        guard externalActivities.contains(activity) else { throw DIssue("Save ended.", code: "chat.error.saveOperationEnded") }
        guard String(data: data, encoding: .utf8) != nil else { throw DIssue(code: "chat.error.artifactNotUTF8") }
        return try await destination.publishWorkflowAsset(data: data, mediaType: "text/plain", name: creationText("chat.creation.retainedTemporaryResult", "Temporary chat · selected result"),
            operationID: "d.chat.retain-temporary-result", details: ["selectedContentSHA256": reference.sha256,
                "provenance": "Explicit content-only copy; private temporary prompt/history not included"]).record.reference
    }
    public private(set) var projectIdentity: UUID?
    public var personalMemories: [ChatMemoryEntry] {
        isTemporary ? [] : (ownsPersonalMemory ? state.memoryEntries : personalMemoryProvider()?.state.memoryEntries)?.filter { $0.scope == .personal } ?? []
    }
    /// Incomplete numeric edits survive view/category changes in this owner.
    /// Valid values persist in configuration; these transient edits are not cold-start state.
    public var parameterText: [String: String] = [:]
    public var invalidParameterFields: Set<String> = []
    // Unsaved editor text only. Never put a rejected prompt in the next request,
    // the project, or a preset. A successful replacement removes this buffer.
    public internal(set) var rejectedPrompts: [UUID: String] = [:]
    public func editSystemPrompt(_ prompt: String, sessionID: UUID) throws {
        do { try setSystemPrompt(prompt, sessionID: sessionID) }
        catch {
            if let issue = error as? DIssue,
               ["project.failure.chatRecordSizeLimit", "chat.error.systemPromptLimit"].contains(issue.code ?? "") {
                rejectedPrompts[sessionID] = prompt
            }
            throw error
        }
    }
    public func hasInvalidParameterText(sessionID: UUID) -> Bool {
        rejectedPrompts[sessionID] != nil || invalidParameterFields.contains { $0.hasPrefix(sessionID.uuidString + ":") }
    }
    public let store: ProjectStore
    @ObservationIgnored let allowsSubmission: @MainActor () -> Bool
    /// Snapshot the choice before search/preparation and save. Resolve files only at admission.
    public let mediaPolicy = ChatMediaPolicy()
    @ObservationIgnored var mediaOfferProvider: (@MainActor (UUID) async -> [ChatMediaOffer])?
    @ObservationIgnored var captureModel: (@MainActor (String) async throws -> WorkflowServices.ModelResolver)?
    private func capture(_ node: WorkflowNode?) async throws -> WorkflowServices.ModelResolver? {
        guard let identity = node?.parameters["modelID"]?.string else { return nil }
        return try await captureModel?(identity)
    }
    @ObservationIgnored let makeServices: @MainActor () throws -> WorkflowServices
    // Observe the separately owned activity leaf even while services are detached for saving.
    private var executionActivity: WorkflowCallActivityState?
    public var executionSnapshot: WorkflowCallActivity? {
        guard let value = executionActivity?.current else { return nil }
        return activeAttemptID == value.stepID || mediaRunID == value.stepID || (activeAttemptID == nil && mediaRunID == nil && value.finished) ? value : nil
    }
    @ObservationIgnored private var services: WorkflowServices?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var stopSignal: Task<Void, Never>?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var writeTail: Task<Void, Error>?
    @ObservationIgnored private var diskRevision: UInt64 = 0
    // A live edit during publication will be saved *after* this snapshot.
    // Account for the extra digit when revision 9 is followed by 10, etc.
    private(set) var exportingRecovery = false
    @ObservationIgnored private(set) var writingRevision: UInt64?
    var admissionBase: UInt64 { writingRevision ?? diskRevision }
    @ObservationIgnored private var mutation: UInt64 = 0
    @ObservationIgnored private var savedMutation: UInt64 = 0
    @ObservationIgnored private(set) var speechService: ChatSpeechService?
    @ObservationIgnored var speechTask: Task<Void, Error>?
    public internal(set) var isTranscribing = false
    public private(set) var speechRecognitionState: ChatSpeechRecognitionState = .idle
    public private(set) var speechPlaybackState: ChatSpeechPlaybackState = .idle
    public var speechDrafts: [UUID: ChatAttachment] { Dictionary(uniqueKeysWithValues: state.sessions.compactMap { session in session.pendingSpeechDraft.map { (session.id, $0) } }) }
    public var speech: ChatSpeechService {
        if let speechService { return speechService }
        let service = ChatSpeechService()
        service.onRecognitionStateChange = { [weak self] in self?.speechRecognitionState = $0 }
        service.onPlaybackStateChange = { [weak self] in self?.speechPlaybackState = $0 }
        speechService = service
        return service
    }
    public var isBusy: Bool { preparingSendSessionID != nil || !externalActivities.isEmpty || !knowledgeCopies.isEmpty || !artifactSaves.isEmpty || isRerankingKnowledge || isAssisting || isRunning || isToolRunning || isMCPConnecting || isMCPStopping || isTranscribing || speechPlaybackState != .idle }
    public private(set) var isCancelling = false
    /// Reserved before asynchronous input preparation and reused by the admitted attempt.
    public private(set) var stopRequestID: UUID?
    /// Publication retries are busy but are not a cancellable model run.
    public var canStopGeneration: Bool { mediaRunID != nil || (isRunning && activeAttemptID != nil) || preparingSendSessionID != nil }
    @ObservationIgnored private var debounceGeneration: UInt64 = 0
    @ObservationIgnored var toolTask: Task<UUID, Error>?
    @ObservationIgnored var activeToolIsMCP = false
    @ObservationIgnored var activeToolIsAutomatic = false
    @ObservationIgnored let webClient: ChatWebSearchClient
    @ObservationIgnored let searchClient: ChatSearchClient
    @ObservationIgnored let pageClient: ChatWebPageClient
    @ObservationIgnored let pythonClient: ChatPythonClient
    @ObservationIgnored let searchCredentials: ChatSearchCredentials
    @ObservationIgnored let injectedSearchCredential: (@Sendable (ChatSearchProvider) async throws -> String)?
    public internal(set) var configuredSearchProviders: Set<ChatSearchProvider> = []
    struct SearchPreview {
        let sessionID: UUID
        let expiresAt: Date
        let response: ChatSearchResponse
    }
    var searchPreviews: [UUID: SearchPreview] = [:]
    public internal(set) var activeToolSessionID: UUID?
    public var isToolRunning: Bool { activeToolSessionID != nil }
    @ObservationIgnored let mcpService: any ChatMCPServing
    @ObservationIgnored var mcpConnectionTask: Task<Void, Error>?
    @ObservationIgnored var mcpDisconnectTask: Task<Void, Never>?
    public internal(set) var isMCPStopping = false
    public internal(set) var mcpSessionID: UUID?
    public internal(set) var mcpStatus: ChatMCPStatus = .disconnected
    public internal(set) var mcpTools: [ChatMCPTool] = []
    public var isMCPConnecting: Bool { mcpConnectionTask != nil }
    public internal(set) var activeAssistanceSessionID: UUID?
    public internal(set) var pendingAssistanceSaveID: UUID?
    public internal(set) var assistancePhase = "" { didSet { assistancePhaseCode = nil; assistancePhaseArguments = nil } }
    public internal(set) var assistancePhaseCode: String?
    public internal(set) var assistancePhaseArguments: [String: String]?
    public internal(set) var assistanceDisplayPhase: ChatAssistancePhase = .idle
    public internal(set) var assistancePhaseSessionID: UUID?
    public var isAssisting: Bool { activeAssistanceSessionID != nil }
    @ObservationIgnored var assistanceTask: Task<Void, Never>?
    @ObservationIgnored var assistanceRetryTask: Task<Void, Error>?
    @ObservationIgnored var assistanceServices: WorkflowServices?
    @ObservationIgnored var assistanceCancelled = false
    @ObservationIgnored var artifactSaves = Set<UUID>()
    public internal(set) var pendingKnowledgeRerankSaveID: UUID?
    public internal(set) var rerankingSessionID: UUID?
    public var isRerankingKnowledge: Bool { rerankingSessionID != nil }
    @ObservationIgnored var rerankTask: Task<[ChatKnowledgeExcerpt], Error>?
    @ObservationIgnored var rerankServices: WorkflowServices?
    @ObservationIgnored var rerankCancelled = false
    public var personalKnowledgeDocuments: [ChatKnowledgeDocument] {
        isTemporary ? [] : (ownsPersonalMemory ? state.knowledgeDocuments : personalMemoryProvider()?.state.knowledgeDocuments) ?? []
    }
    @ObservationIgnored var knowledgeCopies = Set<UUID>()
    @ObservationIgnored var knowledgeIndex: ChatKnowledgeIndex?
    @ObservationIgnored var indexedKnowledge: [UUID: ChatKnowledgeDocument] = [:]

    @ObservationIgnored public var creationText: @MainActor (String, String) -> String = { _, fallback in fallback }

    public init(store: ProjectStore, settings: UserDefaults? = nil, allowsSubmission: @escaping @MainActor () -> Bool = { true },
                ownsPersonalMemory: Bool = false, isTemporary: Bool = false, webClient: ChatWebSearchClient = .init(), mcpService: any ChatMCPServing = ChatMCPService(),
                searchClient: ChatSearchClient = .init(), pageClient: ChatWebPageClient = .init(), pythonClient: ChatPythonClient = .init(),
                searchCredential: (@Sendable (ChatSearchProvider) async throws -> String)? = nil,
                personalMemoryProvider: @escaping @MainActor () -> ChatController? = { nil },
                makeServices: @escaping @MainActor () throws -> WorkflowServices) {
        thinkingPreference = ChatThinkingPreference(settings: settings, persist: !isTemporary)
        self.store = store; self.isTemporary = isTemporary; self.settings = isTemporary ? nil : settings; self.webClient = webClient; self.mcpService = mcpService
        self.searchClient = searchClient; self.pageClient = pageClient
        self.pythonClient = pythonClient
        let credentials = ChatSearchCredentials(settings: settings)
        self.searchCredentials = credentials
        self.injectedSearchCredential = searchCredential
        self.configuredSearchProviders = Set(ChatSearchProvider.allCases.filter { credentials.configured($0) })
        self.ownsPersonalMemory = ownsPersonalMemory && !isTemporary
        if isTemporary { self.personalMemoryProvider = { nil } } else { self.personalMemoryProvider = personalMemoryProvider }
        self.allowsSubmission = allowsSubmission; self.makeServices = makeServices
        mediaPolicy.configure(settings: settings, temporary: isTemporary)
    }
    public var selectedSession: ChatSession? { state.sessions.first { $0.id == state.selectedSessionID } }
    @ObservationIgnored private let transcriptCache = ChatTranscriptCache()
    public var selectedPath: [ChatMessage] {
        guard let selectedSession else { return [] }
        return transcriptStructure(for: selectedSession).path
    }
    public func transcriptStructure(for session: ChatSession) -> ChatTranscriptStructure {
        transcriptCache.structure(for: session)
    }
    public func reusedSearchSource(_ attempt: ChatAttempt?, in session: ChatSession) -> ChatReusedSearchSource? {
        guard let attempt, attempt.sessionID == session.id else { return nil }
        return ChatReusedSearchSource.resolve(attempt) { id in transcriptCache.attempt(id, in: session) }
    }

    public func transcriptAttempt(_ id: UUID?, in session: ChatSession) -> ChatAttempt? {
        transcriptCache.attempt(id, in: session)
    }

    // A second projection of the same interrupted record must not manufacture
    // a new end date or regrant network access on an explicit reload.
    private let recoveryTime = Date()

    public func load() async {
        guard !isLoaded else { return }
        do {
            var loaded = try await store.chatState()
            let interrupted = try Self.recoverInterruptedWork(&loaded, at: recoveryTime)
            let identity = await store.snapshot().id
            guard !isLoaded, !isDiscarding else { return }
            projectIdentity = identity
            state = loaded; diskRevision = loaded.revision; isLoaded = true
            if interrupted { changed() }
            let pending = state.sessions.flatMap { $0.assistanceExecutions ?? [] }.filter { $0.pendingMemoryEntries != nil }
            guard pending.count <= 1 else { throw DIssue(code: "chat.error.multipleAssistanceSaves") }
            pendingAssistanceSaveID = pending.first?.id
            assistancePhaseSessionID = pending.first?.record.source.sessionID
            if pendingAssistanceSaveID != nil { assistancePhase = "个人记忆的保存尚待核对，请显式重试；不会重推理。"; assistancePhaseCode = "chat.error.pendingPersonalMemorySave"; assistanceDisplayPhase = .savePending }
            if mutation != savedMutation { try await flush() }
        } catch {
            let allowed = await store.canRestartUnreadableChat
            canRestartUnreadableChat = allowed && !isLoaded
            self.error = error.localizedDescription; self.errorCode = ChatToolIssue.code(error)
            self.errorArguments = ChatToolIssue.arguments(error)
        }
    }

    public func restartUnreadableChat() async {
        guard !isDiscarding, !isLoaded, canRestartUnreadableChat, !restartingChat,
              !isBusy, allowsSubmission() else { return }
        restartingChat = true
        defer { restartingChat = false }
        do {
            preservedChatFilename = try await store.restartUnreadableChat()
            canRestartUnreadableChat = false
            error = nil; errorCode = nil; errorArguments = nil
            await load()
        } catch {
            canRestartUnreadableChat = false
            self.error = error.localizedDescription
            errorCode = ChatToolIssue.code(error)
            errorArguments = ChatToolIssue.arguments(error)
        }
    }
    func requireReadable() throws {
        guard isLoaded, !isDiscarding else { throw DIssue(error ?? "聊天记录尚未读取或已关闭，不能覆盖原件。", code: errorCode ?? "chat.failure.stateNotLoaded", arguments: errorArguments ?? [:]) }
    }
    func requireLoaded() throws {
        try requireReadable()
        guard saveIssue == nil else { throw DIssue(code: "chat.error.retryChatSave") }
    }
    func index(_ id: UUID, allowingDamaged: Bool = false) throws -> Int {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { throw DIssue(code: "chat.error.missingConversation") }
        guard allowingDamaged || !state.sessions[i].isUnreadable else {
            throw DIssue("Unreadable chat page.", code: "chat.repair.pageTitle")
        }
        return i
    }
    static func derivedTitle(_ source: String, characterLimit: Int = .max, suffix: String = "", fallback: String = "New conversation") -> String {
        let byteLimit = 512 - suffix.utf8.count
        var title = "", byteCount = 0
        for character in source.prefix(characterLimit) {
            let characterBytes = String(character).utf8.count
            guard byteCount + characterBytes <= byteLimit else { break }
            title.append(character)
            byteCount += characterBytes
        }
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { title = fallback }
        return title + suffix
    }
    var hasUnwrittenChanges: Bool { mutation != savedMutation }
    @ObservationIgnored private(set) var switchPausesAutosave = false
    func pauseProjectSwitchAutosave() {
        switchPausesAutosave = true
        debounceGeneration &+= 1
        debounce?.cancel()
        debounce = nil
    }
    func waitForAdmittedWrites() async { _ = await writeTail?.result }
    func resumeProjectSwitchAutosave() {
        switchPausesAutosave = false
        if hasUnwrittenChanges { scheduleSave() }
    }

    func changed(checkpoint: Bool = false) {
        mutation &+= 1
        scheduleSave(checkpoint: checkpoint)
    }
    private func scheduleSave(checkpoint: Bool = false) {
        guard !switchPausesAutosave, !exportingRecovery else { return }
        if checkpoint && debounce != nil { return }
        debounce?.cancel()
        debounceGeneration &+= 1
        let generation = debounceGeneration
        debounce = Task { [weak self] in
            defer { if self?.debounceGeneration == generation { self?.debounce = nil } }
            do { try await Task.sleep(for: .milliseconds(checkpoint ? 2_000 : 350)); try await self?.flush() }
            catch is CancellationError {} catch { self?.saveIssue = error.localizedDescription; self?.saveIssueCode = ChatToolIssue.code(error); self?.saveIssueArguments = ChatToolIssue.arguments(error) }
        }
    }
    public func flush() async throws {
        guard isLoaded else { throw DIssue(error ?? "聊天记录尚未读取。", code: errorCode ?? "chat.failure.stateNotLoaded", arguments: errorArguments ?? [:]) }
        let preceding = writeTail
        let task = Task { @MainActor [self] in
            _ = try? await preceding?.value
            guard mutation != savedMutation else { return }
            guard diskRevision < UInt64.max else { throw DIssue(code: "chat.error.chatRevisionLimit") }
            let snapshot = state, captured = mutation
            writingRevision = diskRevision + 1
            defer { writingRevision = nil }
            let revision = try await store.saveChatState(snapshot, expectedRevision: diskRevision)
            diskRevision = revision; savedMutation = captured; state.revision = revision; saveIssue = nil
            storageLimitRequiresDecision = false
            announcePersistedTerminals(snapshot)
        }
        writeTail = task
        do { try await task.value } catch {
            saveIssue = error.localizedDescription; saveIssueCode = ChatToolIssue.code(error)
            saveIssueArguments = ChatToolIssue.arguments(error)
            if saveIssueCode == "project.failure.chatRecordSizeLimit" { storageLimitRequiresDecision = true }
            throw error
        }
    }
    private func requirePublishedChatResults() throws {
        guard pendingSaveAttemptID == nil, pendingAssistanceSaveID == nil, pendingKnowledgeRerankSaveID == nil else {
            throw DIssue(code: "chat.error.backupPendingSave")
        }
    }
    /// Backup includes durable chat state only. A live or unpublished response must
    /// finish/save first; recheck after the actor hop used by sidecar publication.
    public func prepareForBackup() async throws {
        guard !isTemporary else { throw DIssue(code: "chat.error.temporaryBackup") }
        func requireDurableBoundary() throws {
            guard !isBusy else { throw DIssue(code: "chat.error.backupBusy") }
            try requirePublishedChatResults()
        }
        try requireDurableBoundary()
        try await flush()
        try requireDurableBoundary()
    }
    /// Freeze one durable state before any destination writes. The returned plan
    /// is revision-bound and ProjectBackup verifies every source digest on copy.
    public func sessionBackupPlan(sessionID: UUID) async throws -> ProjectBackupPlan {
        try requireLoaded(); _ = try index(sessionID)
        try await prepareForBackup()
        let revision = state.revision
        let plan = try await store.chatSessionBackupPlan(sessionID: sessionID, expectedChatRevision: revision)
        guard state.revision == revision, !isBusy else { throw DIssue(code: "chat.error.exportChanged") }
        return plan
    }
    /// Use the existing export command even when the whole sidecar no longer
    /// fits. The selected tree still has to fit and pass all archive checks.
    public struct RecoveryReceipt: Sendable {
        fileprivate let sessionID: UUID
        fileprivate let owner: UUID
        fileprivate let generation: UInt64
        fileprivate let revision: UInt64
        fileprivate let url: URL
        fileprivate let archiveID: UUID
        fileprivate let plan: ProjectBackupPlan
        public let needsReload: Bool
        fileprivate let detachedSnapshot: ChatSession?
        fileprivate let pendingAnswer: PendingChatPublication?
        public var isDetached: Bool { plan.detachedFrom != nil }
        public var independentFiles: Bool { plan.files.contains { $0.relativePath == "Recovery/conversation.json" } }
    }
    private let recoveryOwner = UUID()

    private func recoveryPublication(sessionID: UUID) throws -> PendingChatPublication? {
        guard let id = pendingSaveAttemptID else {
            try requirePublishedChatResults()
            return nil
        }
        guard pendingAssistanceSaveID == nil, pendingKnowledgeRerankSaveID == nil,
              let services, services.store === store,
              let session = state.sessions.first(where: { $0.id == sessionID }),
              let attempt = session.attempts.first(where: { $0.id == id && $0.sessionID == sessionID }),
              let publication = services.pendingChatPublication(
                id: attempt.id, node: attempt.node, inputs: attempt.inputs, rawText: attempt.rawText,
                response: attempt.response, languageEnd: attempt.languageEnd) else {
            throw DIssue("Unverified chat result.", code: "chat.error.backupPendingSave")
        }
        return publication
    }

    public var offersConflictRecovery: Bool {
        !isTemporary && mediaRetry == nil && (saveIssueCode == "files.error.projectChanged" || pendingSaveAttemptID != nil)
    }

    /// A pending answer must be proved first. Selection alone has no authored
    /// content, so it never forces a second archive.
    public func conflictRecoverySessions() async throws -> [UUID] {
        let captured = mutation
        var baseline = try await store.localChatBaseline(revision: diskRevision)
        _ = try Self.recoverInterruptedWork(&baseline, at: recoveryTime)
        guard offersConflictRecovery, !isBusy, mutation == captured, baseline.revision == diskRevision else {
            throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let old = Dictionary(uniqueKeysWithValues: baseline.sessions.map { ($0.id, $0) })
        var ids: [UUID] = []
        for session in state.sessions {
            if let pendingSaveAttemptID, session.attempts.contains(where: { $0.id == pendingSaveAttemptID }) {
                ids.insert(session.id, at: 0)
            } else if try old[session.id].map({ try encoder.encode($0) }) != encoder.encode(session) {
                ids.append(session.id)
            }
        }
        return ids
    }

    @discardableResult
    public func exportSessionPackage(sessionID: UUID, to destination: URL,
                                     following first: RecoveryReceipt? = nil) async throws -> RecoveryReceipt? {
        if let first {
            guard first.isDetached, first.owner == recoveryOwner, first.generation == mutation,
                  first.revision == diskRevision, first.sessionID != sessionID, first.url != destination,
                  try recoveryPublication(sessionID: first.sessionID) == first.pendingAnswer else {
                throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
            }
        }
        let recoverable = ["project.failure.chatRecordSizeLimit", "files.error.projectChanged"]
        if pendingSaveAttemptID == nil && !recoverable.contains(saveIssueCode ?? "") {
            let captured = mutation
            let plan: ProjectBackupPlan?
            do { plan = try await sessionBackupPlan(sessionID: sessionID) }
            catch let issue as DIssue where issue.code == "project.failure.chatRecordSizeLimit" &&
                saveIssueCode == issue.code { plan = nil }
            catch ProjectStoreError.externalModification where saveIssueCode == "files.error.projectChanged" {
                plan = nil
            }
            if let plan {
                let activity = try beginExternalActivity(); defer { endExternalActivity(activity) }
                guard mutation == captured, !hasUnwrittenChanges else {
                    throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
                }
                let revision = diskRevision
                let result = try await ProjectBackup.create(plan, at: destination)
                guard (try storageUsage().isAtLimit) || plan.files.contains(where: { $0.relativePath == "Recovery/conversation.json" }) else { return nil }
                guard captured == mutation, revision == diskRevision, !hasUnwrittenChanges else {
                    throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
                }
                try await ProjectBackup.verifyRecovery(at: destination, id: result.id, plan: plan)
                guard captured == mutation, revision == diskRevision, !hasUnwrittenChanges else {
                    throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
                }
                return RecoveryReceipt(sessionID: sessionID, owner: recoveryOwner, generation: captured,
                    revision: revision, url: destination, archiveID: result.id, plan: plan, needsReload: false,
                    detachedSnapshot: nil, pendingAnswer: nil)
            }
        }
        try requireReadable()
        guard !isTemporary, !isBusy, !switchPausesAutosave, allowsSubmission() else {
            throw DIssue("Chat unavailable.", code: "chat.error.backupBusy")
        }
        let publicationOwner = first?.sessionID ?? sessionID
        let pending = try recoveryPublication(sessionID: publicationOwner)
        let activity = UUID()
        externalActivities.insert(activity)
        let captured = mutation, revision = diskRevision, snapshot = state, wasScheduled = debounce != nil
        exportingRecovery = true
        defer {
            endExternalActivity(activity)
            exportingRecovery = false
            if hasUnwrittenChanges && (wasScheduled || mutation != captured) { scheduleSave() }
        }
        debounceGeneration &+= 1
        debounce?.cancel(); debounce = nil
        await waitForAdmittedWrites()
        func checkSnapshot() throws {
            try Task.checkCancellation()
            try requireReadable()
            guard try recoveryPublication(sessionID: publicationOwner) == pending,
                  mutation == captured, diskRevision == revision, externalActivities == [activity],
                  !switchPausesAutosave, allowsSubmission(), writingRevision == nil,
                  pending != nil || recoverable.contains(saveIssueCode ?? "") else {
                throw DIssue(code: "chat.error.exportChanged")
            }
        }
        try checkSnapshot()
        let plan = try await store.chatSessionBackupPlan(sessionID: sessionID, expectedChatRevision: revision,
                                                         recovery: snapshot, allowDetached: true,
                                                         pendingAnswer: first == nil ? pending : nil)
        if let first, plan.conflictStamp != first.plan.conflictStamp {
            throw ProjectStoreError.externalModification
        }
        guard saveIssueCode == "project.failure.chatRecordSizeLimit" || plan.detachedFrom != nil else {
            throw ProjectStoreError.externalModification
        }
        try checkSnapshot()
        let receipt = try await ProjectBackup.create(plan, at: destination)
        try await ProjectBackup.verifyRecovery(at: destination, id: receipt.id, plan: plan)
        try checkSnapshot()
        return RecoveryReceipt(sessionID: sessionID, owner: recoveryOwner, generation: captured,
            revision: revision, url: destination, archiveID: receipt.id, plan: plan, needsReload: true,
            detachedSnapshot: plan.detachedFrom == nil ? nil : snapshot.sessions.first(where: { $0.id == sessionID }),
            pendingAnswer: first == nil ? pending : nil)
    }

    /// A normal portable archive can release one slot only after a second action.
    /// Recovery-only packages and sessions with pending work are never removed here.
    public func retireArchivedSession(_ receipt: RecoveryReceipt) async throws {
        guard !isTemporary, !isBusy, !isDiscarding, !receipt.isDetached, !receipt.needsReload, !receipt.independentFiles,
              receipt.owner == recoveryOwner, try storageUsage().isAtLimit else {
            throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
        }
        let activity = try beginExternalActivity()
        defer { endExternalActivity(activity) }
        try requirePublishedChatResults()
        func check() throws {
            try Task.checkCancellation()
            guard receipt.generation == mutation, receipt.revision == diskRevision, writingRevision == nil,
                  !hasUnwrittenChanges, saveIssue == nil, !switchPausesAutosave, allowsSubmission(),
                  externalActivities == [activity], !isRunning, !isToolRunning, !isAssisting,
                  !isRerankingKnowledge, !isTranscribing, !isDiscarding, preparingSendSessionID == nil else {
                throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
            }
        }
        try check()
        let captured = state
        var next = captured
        let i = try index(receipt.sessionID)
        next.sessions.remove(at: i)
        if next.selectedSessionID == receipt.sessionID { next.selectedSessionID = next.sessions.first?.id }
        try next.validate()
        next.revision = try ProjectStore.chatWrite(next, after: diskRevision).revision
        _ = try await store.verifiedChatBaseline(revision: diskRevision)
        let seal = try await ProjectBackup.verifyRecovery(at: receipt.url, id: receipt.archiveID, plan: receipt.plan)
        try check()
        let retirement = ProjectStore.HistoryRetirement(plan: receipt.plan, destination: receipt.url, seal: seal)
        let preceding = writeTail
        let publication = Task { @MainActor [self, next] in
            _ = await preceding?.result
            try check()
            let revision: UInt64
            do {
                writingRevision = next.revision
                defer { writingRevision = nil }
                revision = try await store.saveChatState(next, expectedRevision: receipt.revision,
                                                         retiring: retirement, afterPublication: nil)
            } catch let failure as ProjectStore.UnconfirmedRetirement {
                // Retry Save must write the retained conversation, even if no
                // editor mutation arrived while the directory was syncing.
                mutation &+= 1
                saveIssue = failure.cause.localizedDescription
                saveIssueCode = ChatToolIssue.code(failure.cause)
                saveIssueArguments = ChatToolIssue.arguments(failure.cause)
                throw failure.cause
            }
            do {
                try check()
                guard state == captured else { throw ProjectStoreError.externalModification }
            } catch {
                // A late edit owns the live sessions. Only advance their disk
                // baseline so the queued save can preserve the entire tree.
                diskRevision = revision
                state.revision = revision
                changed()
                throw error
            }
            diskRevision = revision
            mutation &+= 1
            savedMutation = mutation
            state = next
        }
        writeTail = publication
        try await withTaskCancellationHandler {
            try await publication.value
        } onCancel: { publication.cancel() }
    }

    /// Called only after a second, explicit user action. Other sessions and
    /// project-wide edits stay in memory and must still pass the usual save gate.
    /// Only a complete set from one generation can resolve a conflict. No
    /// session is released while another archive can still fail verification.
    public func reloadExportedSessions(_ receipts: [RecoveryReceipt]) async throws {
        guard let receipt = receipts.first,
              receipts.count == 1 || (receipt.isDetached && receipts.allSatisfy({
                  $0.isDetached && $0.needsReload && $0.owner == receipt.owner &&
                  $0.generation == receipt.generation && $0.revision == receipt.revision &&
                  $0.plan.conflictStamp == receipt.plan.conflictStamp
              }) && Set(receipts.map(\.sessionID)).count == receipts.count) else {
            throw DIssue("Unconfirmed chat edits.", code: "chat.recovery.unconfirmedEdits")
        }
        let activity = UUID()
        func check(writing: Bool = false) throws {
            try Task.checkCancellation()
            try requireReadable()
            guard receipt.needsReload, receipt.owner == recoveryOwner, receipt.generation == mutation, receipt.revision == diskRevision,
                  !switchPausesAutosave, allowsSubmission(), writing || writingRevision == nil, externalActivities.isSubset(of: [activity]),
                  try recoveryPublication(sessionID: receipt.sessionID) == receipt.pendingAnswer,
                  receipt.isDetached || saveIssueCode == "project.failure.chatRecordSizeLimit" else {
                throw DIssue("Conversation changed.", code: "chat.error.exportChanged")
            }
        }
        guard !isBusy, !isTemporary else { throw DIssue("Busy", code: "chat.error.backupBusy") }
        // An automatic save may still be writing the same content; it is awaited below.
        try check(writing: true)
        externalActivities.insert(activity)
        exportingRecovery = true
        defer { endExternalActivity(activity); exportingRecovery = false }
        debounceGeneration &+= 1
        debounce?.cancel(); debounce = nil
        await waitForAdmittedWrites()
        try check()
        var baseline = try await store.verifiedChatBaseline(revision: receipt.revision,
            detachedPlan: receipt.isDetached ? receipt.plan : nil)
        let interrupted = try Self.recoverInterruptedWork(&baseline, at: recoveryTime)
        try check()
        var next = state
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var recoveredAttempts: Set<UUID> = []
        for item in receipts {
            guard let i = next.sessions.firstIndex(where: { $0.id == item.sessionID }) else {
                throw ProjectStoreError.externalModification
            }
            if receipt.isDetached {
                guard let snapshot = item.detachedSnapshot,
                      try encoder.encode(snapshot) == encoder.encode(next.sessions[i]) else {
                    throw ProjectStoreError.externalModification
                }
                recoveredAttempts.formUnion(next.sessions[i].attempts.map(\.id))
            }
            if let prior = baseline.sessions.first(where: { $0.id == item.sessionID }) {
                next.sessions[i] = prior
            } else {
                next.sessions.remove(at: i)
                if next.selectedSessionID == item.sessionID { next.selectedSessionID = next.sessions.first?.id }
            }
        }
        if receipt.isDetached { next.selectedSessionID = baseline.selectedSessionID }
        try next.validate()
        // Never discharge a different draft or project-wide edit.
        var matchesBaseline = try encoder.encode(next) == encoder.encode(baseline)
        if receipt.isDetached {
            guard matchesBaseline else {
                throw DIssue("Unconfirmed chat edits.", code: "chat.recovery.unconfirmedEdits")
            }
        } else if interrupted && matchesBaseline {
            // Persist interrupted markers whenever a new revision still fits.
            // At the byte ceiling the same projection is recoverable on every
            // load. Only that exact match may leave the source bytes untouched.
            do {
                _ = try ProjectStore.chatWrite(next, after: diskRevision)
                matchesBaseline = false
            } catch let issue as DIssue where issue.code == "project.failure.chatRecordSizeLimit" {
                // No pending user edits differ from the verified baseline.
            }
        }
        // Last suspension before discarding any live state. Validate both the
        // rescue package and the in-memory owner after preparing the comparison.
        var seals: [ProjectBackup.VerifiedRecovery] = []
        for item in receipts {
            seals.append(try await ProjectBackup.verifyRecoveryContents(at: item.url, id: item.archiveID, plan: item.plan))
            try check()
        }
        if receipt.isDetached {
            _ = try await store.verifiedChatBaseline(revision: receipt.revision, detachedPlan: receipt.plan)
            try check()
            for (item, seal) in zip(receipts, seals) {
                try seal.checkUnchanged(item.plan, at: item.url)
            }
        }
        if matchesBaseline {
            if receipt.isDetached {
                pendingTerminalNotices.subtract(recoveredAttempts)
                if receipt.pendingAnswer != nil {
                    pendingSaveAttemptID = nil
                    services = nil
                    error = nil
                }
            }
            state = next
            mutation &+= 1
            savedMutation = mutation
            saveIssue = nil
        } else {
            state = next
            changed()
            try await flush()
        }
    }

    /// Admit a first editor draft as one state publication. Publishing an empty
    /// selected session first would make its native editor discard valid Undo.
    // Never use a projected size as authority to write. The store repeats
    // admission using the committed bytes, under its own revision check.
    @ObservationIgnored private var projectedLedger: ChatLedger?
    func projected(_ candidate: ChatState, reserve: Int = 0) throws -> ChatLedger {
        do {
            var value = try ProjectStore.chatWrite(candidate, after: admissionBase, reserve: reserve,
                                                   previous: projectedLedger, inline: isTemporary)
            value.additions.removeAll()
            projectedLedger = value
            storageLimitRequiresDecision = false
            return value
        } catch let issue as DIssue where issue.code == "project.failure.chatRecordSizeLimit" {
            storageLimitRequiresDecision = true
            throw issue
        }
    }

    func admit(_ candidate: ChatState, startingRequest: Bool = false) throws {
        try candidate.validate(reusing: state)
        guard candidate.storageLimitBytes != nil else { projectedLedger = nil; return }
        _ = try projected(candidate, reserve: startingRequest ? 4096 : 0)
    }

    /// A blocked send is not a submitted request. The editor retains the user's
    /// draft, and only an explicit retry can generate after the limit changes.
    public private(set) var storageLimitRequiresDecision = false
    public func storageUsage() throws -> ChatStorageUsage {
        try ChatLedger.make(state, previous: projectedLedger, inline: isTemporary).usage()
    }

    /// Allow recovery from a capacity error, never from an ownership conflict.
    /// A lower limit cannot discard any already-written or pending content.
    public func setStorageLimit(bytes: Int?) async throws {
        guard isLoaded, !isBusy, !isDiscarding, !exportingRecovery, !switchPausesAutosave,
              saveIssue == nil || saveIssueCode == "project.failure.chatRecordSizeLimit" else {
            throw DIssue("Chat unavailable.", code: "chat.error.backupBusy")
        }
        var next = state
        next.storageLimitBytes = bytes
        try admit(next)
        state = next
        changed()
        try await flush()
        storageLimitRequiresDecision = false
    }

    public func setPreset(_ preset: ChatPromptPreset) throws {
        try requireLoaded(); guard !preset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                  preset.name.utf8.count <= 256, preset.prompt.utf8.count <= 65_536 else { throw DIssue(code: "chat.error.invalidPreset") }
        var candidate = state
        if let i = candidate.presets.firstIndex(where: { $0.id == preset.id }) { candidate.presets[i] = preset }
        else { candidate.presets.append(preset) }
        try admit(candidate); state = candidate; changed()
    }
    public func removePreset(_ id: UUID) throws { try requireLoaded(); state.presets.removeAll { $0.id == id }; changed() }
    /// Applying copies future settings; later preset edits never mutate this copy.
    public func applyPreset(_ id: UUID, sessionID: UUID) throws {
        try requireLoaded(); let i = try index(sessionID)
        guard let preset = state.presets.first(where: { $0.id == id }) else { throw DIssue(code: "chat.error.missingPreset") }
        // Presets can cross projects and catalog versions. Historical records remain
        // readable, but applying one is a new selection, never a model substitution.
        if let node = preset.configuration {
            guard let id = node.parameters["modelID"]?.string, id.hasPrefix("text:"),
                  DeclaredModel.route(node.operationID).map({ route in
                      route.model.offered && route.identity == id && route.chatReady
                  }) ?? (TextModelProfiles.byRevision[String(id.dropFirst(5))].map({ spec in
                      spec.offered && spec.profile.operationID == node.operationID &&
                          TextModelProfiles.vlmSpecifications.contains { $0.profile.revision == spec.profile.revision }
                  }) ?? (CompiledTextRegistration.identity(id).map({
                      $0.offered && $0.orderedMessages && $0.operation == node.operationID
                  }) == true)) else {
                throw DIssue(code: "chat.error.orderedMessageModel")
            }
        }
        let configuration = try preset.configuration.map(Self.chatConfiguration)
        var candidate = state
        candidate.sessions[i].systemPrompt = preset.prompt
        candidate.sessions[i].selectionInstruction = preset.selectionInstruction
        if let configuration { candidate.sessions[i].configuration = configuration }
        try admit(candidate)
        state = candidate
        rejectedPrompts.removeValue(forKey: sessionID)
        if configuration != nil {
            let prefix = sessionID.uuidString + ":"
            parameterText = parameterText.filter { !$0.key.hasPrefix(prefix) }
            invalidParameterFields = invalidParameterFields.filter { !$0.hasPrefix(prefix) }
        }
        changed()
    }
    @discardableResult public func copyPreset(_ id: UUID, name: String) throws -> UUID {
        try requireLoaded()
        guard let source = state.presets.first(where: { $0.id == id }) else { throw DIssue(code: "chat.error.missingPreset") }
        let copy = ChatPromptPreset(name: name, prompt: source.prompt, configuration: source.configuration,
                                    selectionInstruction: source.selectionInstruction)
        try setPreset(copy); return copy.id
    }
    /// Import always creates new preset identities. Replacement is a separate edit.
    public func importPresets(_ data: Data) throws {
        try requireLoaded(); let presets = try ChatPresetFile.decode(data)
        var candidate = state
        candidate.presets += presets.map { .init(name: $0.name, prompt: $0.prompt,
            configuration: $0.configuration, selectionInstruction: $0.selectionInstruction) }
        try admit(candidate); state = candidate; changed()
    }
    public private(set) var preparingSendSessionID: UUID?
    var preparingSendCancelled = false
    private(set) var preparingFrozenComparison = false
    @ObservationIgnored private var preparationWaiters: [CheckedContinuation<Void, Never>] = []
    var automaticSearchIncluded = false
    public func hasPendingAutomaticSearch(for session: ChatSession) -> Bool {
        session.webOptions?.allowed == true && session.webOptions?.automaticSearch == true &&
        session.webOptions?.provider != nil && !session.archived && session.contextChoices?.deletedAt == nil &&
        !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isRunning &&
        !(preparingSendSessionID == session.id && automaticSearchIncluded)
    }

    private func beginInputPreparation(_ sessionID: UUID, frozenComparison: Bool) throws {
        guard allowsSubmission(), !isDiscarding, !isRunning, pendingSaveAttemptID == nil else {
            throw DIssue(code: "chat.error.chatBusy")
        }
        guard preparingSendSessionID == nil else { throw DIssue(code: "chat.phase.preparing") }
        preparingSendSessionID = sessionID
        stopRequestID = UUID()
        preparingSendCancelled = false
        automaticSearchIncluded = false
        preparingFrozenComparison = frozenComparison
    }

    private func finishInputPreparation() {
        preparingSendSessionID = nil
        automaticSearchIncluded = false
        preparingFrozenComparison = false
        if !isRunning { isCancelling = false; stopRequestID = nil }
        let waiters = preparationWaiters
        preparationWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private static func requireCurrentSupply(_ node: WorkflowNode) throws {
        guard let model = node.parameters["modelID"]?.string, !model.isEmpty,
              WorkflowModelRoutes.admitsNewChat(node.operationID),
              WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: model) else {
            throw DIssue("No longer supplied", code: "model.availability.notInThisVersion")
        }
    }

    public func send(sessionID: UUID) async throws {
        try requireLoaded()
        guard !hasInvalidParameterText(sessionID: sessionID) else {
            throw DIssue(code: "chat.error.invalidAnswerSettings")
        }
        guard allowsSubmission(), !isRunning, pendingSaveAttemptID == nil else { throw DIssue(code: "chat.error.chatBusyRetrySave") }
        guard preparingSendSessionID == nil else { throw DIssue(code: "chat.phase.preparing") }
        let initial = state.sessions[try index(sessionID)]
        if initial.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let user = try initial.path(to: initial.selectedLeafID).last, user.role == .user {
            try await regenerate(user.id, sessionID: sessionID)
            return
        }
        try beginInputPreparation(sessionID, frozenComparison: false)
        defer { finishInputPreparation() }
        let selectedAtStart = state.selectedSessionID
        if let node = initial.configuration { try Self.requireCurrentSupply(node) }
        let captured = try await capture(initial.configuration)
        try validatePreparingSend(sessionID, selectedAtStart: selectedAtStart)
        guard state.sessions[try index(sessionID)] == initial else { throw DIssue(code: "chat.error.sessionChangedBeforeRun") }
        let search = try await prepareAutomaticWeb(sessionID: sessionID, selectedAtStart: selectedAtStart)
        try validatePreparingSend(sessionID, selectedAtStart: selectedAtStart)
        let i = try index(sessionID), session = state.sessions[i]
        guard !session.archived, session.contextChoices?.deletedAt == nil, let node = session.configuration,
              !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DIssue(code: "chat.error.enterMessageModel") }
        let path = try session.path(to: session.selectedLeafID)
        guard path.last?.role != .user else { throw DIssue(code: "chat.error.pendingUserReply") }
        let prepared = try await prepared(path, session: session, prompt: session.draft, attachments: session.attachments, node: node, excerpts: session.knowledgeExcerpts ?? [], automaticSearch: search)
        try validatePreparingSend(sessionID, selectedAtStart: selectedAtStart)
        try ChatAutomaticWebInput(session).validate(state.sessions[try index(sessionID)])
        let user = ChatMessage(parentID: session.selectedLeafID, role: .user, text: session.draft, attachments: session.attachments, knowledgeExcerpts: session.knowledgeExcerpts)
        try await launch(sessionID: sessionID, user: user, captured: captured, prepared: prepared,
                         systemPrompt: session.systemPrompt, outputFormat: session.outputFormat, expectedLeafID: session.selectedLeafID, clearDraft: true, automaticSearch: search, preparedSend: true)
    }
    public func regenerate(_ userMessageID: UUID, sessionID: UUID) async throws {
        try requireLoaded()
        guard !hasInvalidParameterText(sessionID: sessionID) else {
            throw DIssue(code: "chat.error.invalidAnswerSettings")
        }
        guard allowsSubmission(), !isRunning, pendingSaveAttemptID == nil else { throw DIssue(code: "chat.error.chatBusy") }
        let session = state.sessions[try index(sessionID)]
        guard !session.archived, session.contextChoices?.deletedAt == nil, var node = session.configuration,
              let user = session.messages.first(where: { $0.id == userMessageID && $0.role == .user }) else { throw DIssue(code: "chat.error.needUserMessageModel") }
        if WorkflowModelRoutes.canChooseSeed(node.operationID) {
            let previousSeeds = Set(session.attempts.filter { $0.userMessageID == userMessageID }
                .compactMap { $0.node.parameters["seed"]?.string })
            var seed = UInt64.random(in: .min ... .max)
            while previousSeeds.contains(String(seed)) { seed = UInt64.random(in: .min ... .max) }
            node.parameters["seed"] = .text(String(seed))
        }
        let prior = try session.path(to: user.parentID)
        try beginInputPreparation(sessionID, frozenComparison: true)
        defer { finishInputPreparation() }
        let selection = state.selectedSessionID
        let captured = try await capture(node)
        try validatePreparingSend(sessionID, selectedAtStart: selection)
        guard state.sessions[try index(sessionID)] == session else { throw DIssue(code: "chat.error.sessionChangedBeforeRun") }
        let prepared = try await prepared(prior, session: session, prompt: user.text, attachments: user.attachments, node: node, excerpts: user.knowledgeExcerpts ?? [])
        try validatePreparingSend(sessionID, selectedAtStart: selection)
        try await launch(sessionID: sessionID, user: user, captured: captured, prepared: prepared,
                         systemPrompt: session.systemPrompt, outputFormat: session.outputFormat, expectedLeafID: session.selectedLeafID, clearDraft: false, preparedSend: true)
    }

    /// Fixed question/context/media with explicitly chosen model settings. The same
    /// runtime serializes work; this does not create parallel model residency.
    public func compare(_ attemptID: UUID, configuration: WorkflowNode, sessionID: UUID) async throws {
        try requireLoaded(); let session = state.sessions[try index(sessionID)]
        guard let original = session.attempts.first(where: { $0.id == attemptID }),
              original.status != .running, original.status != .saving,
              let user = session.messages.first(where: { $0.id == original.userMessageID }),
              configuration.parameters["modelID"]?.string?.isEmpty == false,
              WorkflowModelRoutes.admitsNewChat(configuration.operationID) else {
            throw DIssue(code: "chat.error.compareNeedsFixedQuestion")
        }
        var node = try Self.chatConfiguration(configuration)
        node.parameters["task"] = .text("")
        node.parameters["messagesJSON"] = .text(original.messagesJSON)
        if WorkflowModelRoutes.canChooseSeed(node.operationID),
           (node.parameters["seed"]?.string ?? "").isEmpty {
            node.parameters["seed"] = .text(String(UInt64.random(in: .min ... .max)))
        }
        try WorkflowRegistry.standard.validate(node)
        let refs = original.inputs.values.flatMap { $0.datum?.assetReferences ?? [] }
        guard (node.parameters["maximumPromptTokens"]?.integer ?? 0) > 0 else {
            throw DIssue(code: "chat.error.compareContextBudget")
        }
        try beginInputPreparation(sessionID, frozenComparison: true)
        defer { finishInputPreparation() }
        let selection = state.selectedSessionID
        let captured = try await capture(node)
        try validatePreparingSend(sessionID, selectedAtStart: selection)
        guard state.sessions[try index(sessionID)] == session else { throw DIssue(code: "chat.error.sessionChangedBeforeRun") }
        for reference in refs {
            _ = try await store.workflowData(reference)
            try validatePreparingSend(sessionID, selectedAtStart: selection)
        }
        try validatePreparingSend(sessionID, selectedAtStart: selection)
        try requireLoaded()
        guard state.sessions[try index(sessionID)].selectedLeafID == session.selectedLeafID else { throw CancellationError() }
        try await launch(sessionID: sessionID, user: user, captured: captured, prepared: (node, original.messagesJSON, original.inputs, original.memoryUses ?? [], []),
                         systemPrompt: original.systemPrompt, outputFormat: original.outputFormat, expectedLeafID: session.selectedLeafID,
                         clearDraft: false, comparisonSourceAttemptID: attemptID, preparedSend: true)
    }

    /// Replay the captured request, not settings or history edited since that attempt.
    public func reproduce(_ attemptID: UUID, sessionID: UUID) async throws {
        try requireLoaded()
        let session = state.sessions[try index(sessionID)]
        guard !session.archived, session.contextChoices?.deletedAt == nil else {
            throw DIssue(code: "chat.clarity.reasonArchived")
        }
        guard let attempt = session.attempts.first(where: { $0.id == attemptID }) else {
            throw DIssue(code: "chat.error.missingAttempt")
        }
        guard !isRunning, pendingSaveAttemptID == nil,
              attempt.status != .running, attempt.status != .saving else {
            throw DIssue(code: "chat.error.chatBusy")
        }
        guard let user = session.messages.first(where: { $0.id == attempt.userMessageID }) else {
            throw DIssue(code: "chat.error.missingMessage")
        }
        guard let seed = attempt.node.parameters["seed"]?.string, UInt64(seed) != nil else {
            throw DIssue(code: "chat.error.replayMissingParameters", diagnosticKey: "diagnostic.chat.error.replayMissingParameters")
        }
        try await launch(sessionID: sessionID, user: user,
            prepared: (attempt.node, attempt.messagesJSON, attempt.inputs, attempt.memoryUses ?? [], []),
            systemPrompt: attempt.systemPrompt, outputFormat: attempt.outputFormat, expectedLeafID: session.selectedLeafID,
            clearDraft: false, replayedAttemptID: attemptID)
    }
    // Used after every asynchronous source read, immediately before mutating history.
    static func validatePreparedSummaries(_ summaries: [ChatContextSummary], session: ChatSession, parentID: UUID?) throws {
        let path = try session.path(to: parentID)
        for summary in summaries {
            guard let latest = session.contextSummaries?.filter({ $0.id == summary.id }).max(by: { $0.revision < $1.revision }),
                  latest == summary, latest.enabled else { throw DIssue(code: "chat.error.summaryChanged") }
            try summary.source.validateAncestor(of: session, path: path)
        }
    }
    private func bindPreviews(_ service: WorkflowServices, sessionID: UUID, attemptID: UUID, assistantID: UUID) {
        // Pressure retry reuses the frozen request ID. A callback retained by
        // the previous submission must not write into the replacement bubble.
        let preview = thoughtPreview
        @MainActor func ownsThought(_ chat: ChatController, _ requestID: UUID) -> Bool {
            guard chat.thoughtPreview === preview, !preview.hasAnswer,
                  chat.isRunning, !chat.isCancelling, !chat.isDiscarding,
                  requestID == attemptID, chat.activeAttemptID == attemptID, chat.activeSessionID == sessionID,
                  let owner = chat.state.sessions.first(where: { $0.id == sessionID }),
                  let attempt = owner.attempts.last(where: { $0.id == attemptID }) else { return false }
            return attempt.sessionID == sessionID && attempt.assistantMessageID == assistantID &&
                attempt.status == .running && WorkflowTextSampling.usesThinking(attempt.node.parameters)
        }
        service.languageThoughtPreviewChanged = { [weak self] requestID, value in
            guard let self, ownsThought(self, requestID) else { return }
            preview.text = value
        }
        service.languageReasoningChanged = { [weak self] requestID, active in
            guard let self, ownsThought(self, requestID) else { return }
            self.showingReasoning = active
        }
        service.languagePreviewChanged = { [weak self] stepID, text in
            guard let self, self.thoughtPreview === preview, self.isRunning,
                  stepID == attemptID, self.activeAttemptID == stepID, !text.isEmpty,
                  let si = self.state.sessions.firstIndex(where: { $0.id == sessionID }),
                  let ai = self.state.sessions[si].attempts.firstIndex(where: { $0.id == attemptID }),
                  self.state.sessions[si].attempts[ai].status == .running,
                  self.state.sessions[si].attempts[ai].rawText != text else { return }
            preview.observeAnswer(text)
            if preview.hasAnswer && self.showingReasoning { self.showingReasoning = false }
            self.markSearchGenerationStarted(sessionID: sessionID, attemptID: attemptID)
            self.state.sessions[si].attempts[ai].rawText = text
            self.changed(checkpoint: true)
        }
    }

    private func launch(sessionID: UUID, user: ChatMessage, captured: WorkflowServices.ModelResolver? = nil,
                        prepared sourceRequest: (WorkflowNode, String, [String: WorkflowValue], [ChatMemoryUse], [ChatContextSummary]),
                        systemPrompt: String, outputFormat: ChatOutputFormat?, expectedLeafID: UUID?, clearDraft: Bool,
                        replayedAttemptID: UUID? = nil, comparisonSourceAttemptID: UUID? = nil, automaticSearch: ChatAutomaticSearch? = nil, preparedSend: Bool = false) async throws {
        guard preparingSendSessionID == nil || (preparedSend && preparingSendSessionID == sessionID && !preparingSendCancelled) else {
            throw DIssue(code: "chat.phase.preparing")
        }
        try Task.checkCancellation()
        try requireLoaded()
        let node: WorkflowNode, additions: [ChatMediaOffer]?
        if preparedSend, replayedAttemptID == nil, comparisonSourceAttemptID == nil {
            let selected = state.selectedSessionID
            (node, additions, _) = try await addingMediaTools(to: sourceRequest.0, sessionID: sessionID, inputs: sourceRequest.2, submitted: captured)
            try validatePreparingSend(sessionID, selectedAtStart: selected)
        } else {
            (node, additions) = (sourceRequest.0, nil)
        }
        let prepared = (node, sourceRequest.1, sourceRequest.2, sourceRequest.3, sourceRequest.4)
        try Self.requireCurrentSupply(prepared.0)
        try Self.validateDeclaredMedia(prepared.2, node: prepared.0)
        // A replay uses the immutable attempt, never the currently edited fields.
        guard replayedAttemptID != nil || !hasInvalidParameterText(sessionID: sessionID) else {
            throw DIssue(code: "chat.error.invalidAnswerSettings")
        }
        guard allowsSubmission(), !isRunning, pendingSaveAttemptID == nil else {
            throw DIssue(code: "chat.error.generationStarted")
        }
        let i = try index(sessionID)
        guard !state.sessions[i].archived, state.sessions[i].contextChoices?.deletedAt == nil else {
            throw DIssue(code: "chat.error.sessionChangedBeforeRun")
        }
        // A rejected replay may not have reached the engine. Follow its replay
        // links to the original receipt, never a comparison or a nearby reply.
        let replayChain: [ChatAttempt]? = try replayedAttemptID.map { source in
            let attempts = state.sessions[i].attempts
            var id = source, seen = Set<UUID>()
            var lineage: [ChatAttempt] = []
            while true {
                guard seen.insert(id).inserted,
                      let original = attempts.last(where: { $0.id == id }),
                      original.sessionID == sessionID, original.userMessageID == user.id,
                      original.node == prepared.0, original.inputs == prepared.2 else {
                    throw DIssue(code: "workflow.issue.modelIdentityMismatch")
                }
                lineage.append(original)
                guard let parent = original.replayedAttemptID else { return lineage }
                // A fork contains the chosen path only, not its sibling answers.
                if !attempts.contains(where: { $0.id == parent }) {
                    guard state.sessions[i].originSessionID != nil,
                          lineage.contains(where: { $0.output != nil || $0.executionRecords?.isEmpty == false }) else {
                        throw DIssue(code: "workflow.issue.modelIdentityMismatch")
                    }
                    return lineage
                }
                id = parent
            }
        }
        try validateMemoryUses(prepared.3, session: state.sessions[i])
        try Self.validatePreparedSummaries(prepared.4, session: state.sessions[i], parentID: user.parentID)
        let firstMessageTitle = clearDraft && state.sessions[i].contextChoices?.manuallyNamed != true && !state.sessions[i].messages.contains(where: { $0.role == .user })
            ? Self.derivedTitle(user.text, characterLimit: 80, fallback: creationText("quick.textWorkspace.newConversation", "New conversation")) : nil
        let attemptID = stopRequestID ?? UUID(), assistantID = UUID()
        let assistant = ChatMessage(id: assistantID, parentID: user.id, role: .assistant, text: "", attemptID: attemptID)
        var attempt = ChatAttempt(id: attemptID, sessionID: sessionID, userMessageID: user.id,
                                  assistantMessageID: assistantID, node: prepared.0, messagesJSON: prepared.1,
                                  inputs: prepared.2, systemPrompt: systemPrompt)
        if let originalID = replayedAttemptID {
            attempt.mediaOffers = state.sessions[i].attempts.last { $0.id == originalID }?.mediaOffers
        } else {
            attempt.mediaOffers = additions
        }
        try attempt.validateMediaOffers()
        attempt.memoryUses = prepared.3.isEmpty ? nil : prepared.3
        attempt.outputFormat = outputFormat
        attempt.automaticSearch = automaticSearch
        attempt.replayedAttemptID = replayedAttemptID
        attempt.comparisonSourceAttemptID = comparisonSourceAttemptID
        var candidate = state
        if !candidate.sessions[i].messages.contains(where: { $0.id == user.id }) { candidate.sessions[i].messages.append(user) }
        guard attempt.hasMatchingSnapshot else { throw ChatLedger.corrupt }
        let previous = candidate.sessions[i].attempts.last?.frozenInput
        let input = ChatFrozenInput(attempt.messagesJSON, after: previous, previous: previous?.bytes ?? Data())
        candidate.sessions[i].messages.append(assistant)
        candidate.sessions[i].attempts.append(attempt.sharing(input))
        if candidate.sessions[i].selectedLeafID == expectedLeafID { candidate.sessions[i].selectedLeafID = assistantID }
        if clearDraft {
            if candidate.sessions[i].draft == user.text && candidate.sessions[i].attachments == user.attachments {
                candidate.sessions[i].draft = ""; candidate.sessions[i].attachments = []
                if candidate.sessions[i].knowledgeExcerpts == user.knowledgeExcerpts { candidate.sessions[i].knowledgeExcerpts = nil }
            }
            if let firstMessageTitle { candidate.sessions[i].title = firstMessageTitle }
        }
        try admit(candidate, startingRequest: true)
        state = candidate
        mediaPolicy.submitted(attemptID, in: sessionID, eligible: additions != nil &&
            state.selectedSessionID == sessionID && state.sessions[i].selectedLeafID == assistantID)
        changed(); isCancelling = false; error = nil; executionActivity = nil; isRunning = true; activeSessionID = sessionID; activeAttemptID = attemptID; showingReasoning = false; phase = "正在保存冻结输入…"; executionPhase = .preparing
        stopRequestID = attemptID
        pendingTerminalNotices.insert(attemptID)
        thoughtPreview = ChatThoughtPreview()
        runTask = Task { [self] in
            defer { thoughtPreview.text = ""; isRunning = false; isCancelling = false; activeSessionID = nil; activeAttemptID = nil; runTask = nil
                    stopRequestID = nil; stopSignal = nil
                    if pendingSaveAttemptID == nil { services = nil }
                    if let finished = state.sessions.first(where: { $0.id == sessionID })?.attempts.first(where: { $0.id == attemptID }),
                       finished.status == .completed, pendingSaveAttemptID == nil { scheduleAssistance(sessionID: sessionID) } }
            do {
                try await flush() // Immutable attempt is durable before model admission.
                if isCancelling { throw CancellationError() }
                let service = try makeServices(); services = service; executionActivity = service.activity
                service.progress = { [weak self] value in
                    guard let self, self.stopRequestID == attemptID, !self.isCancelling else { return }
                    self.phase = value
                }
                service.progressEvent = { [weak self] message in
                    guard let self, self.stopRequestID == attemptID,
                          !self.isCancelling || message.code == "savingResult" else { return }
                    self.executionPhase = .updated(by: message.code, previous: self.executionPhase, cancelling: self.isCancelling)
                    if ["phase.running", "phase.generatingRaw"].contains(message.code) {
                        self.markSearchGenerationStarted(sessionID: sessionID, attemptID: attemptID)
                    }
                }
                bindPreviews(service, sessionID: sessionID, attemptID: attemptID, assistantID: assistantID)
                service.languageContentChanged = { [weak self] stepID, content in
                    guard let self, stepID == attemptID,
                          let si = self.state.sessions.firstIndex(where: { $0.id == sessionID }),
                          let ai = self.state.sessions[si].attempts.firstIndex(where: { $0.id == attemptID }) else { return }
                    if self.activeAttemptID == stepID { self.thoughtPreview.text = "" }
                    if !content.rawText.isEmpty { self.markSearchGenerationStarted(sessionID: sessionID, attemptID: attemptID) }
                    self.state.sessions[si].attempts[ai].rawText = content.rawText
                    self.state.sessions[si].attempts[ai].response = content.response
                    self.state.sessions[si].attempts[ai].languageEnd = content.end
                    self.state.sessions[si].attempts[ai].status = .saving
                    self.changed()
                }
                service.languageRetryStarted = { [weak self, weak service] stepID in
                    guard let self, let service, stepID == attemptID, self.activeAttemptID == attemptID, !self.isCancelling,
                          let si = self.state.sessions.firstIndex(where: { $0.id == sessionID }),
                          let ai = self.state.sessions[si].attempts.firstIndex(where: { $0.id == attemptID }) else { return }
                    self.thoughtPreview.text = ""
                    self.thoughtPreview = ChatThoughtPreview()
                    self.bindPreviews(service, sessionID: sessionID, attemptID: attemptID, assistantID: assistantID)
                    // The stopped prefix is already a durable asset. Reopen the
                    // stream projection for this explicitly authorized submission.
                    self.state.sessions[si].attempts[ai].status = .running
                    self.state.sessions[si].attempts[ai].rawText = ""
                    self.state.sessions[si].attempts[ai].response = nil
                    self.state.sessions[si].attempts[ai].languageEnd = nil
                    self.showingReasoning = false
                    self.executionPhase = .preparing
                    self.changed()
                }
                if isCancelling { throw CancellationError() }
                if let replayChain {
                    var originals: [ModelReference] = []
                    for source in replayChain {
                        try Task.checkCancellation()
                        guard !isCancelling else { throw CancellationError() }
                        originals += try await frozenModelReferences(for: source)
                    }
                    if replayChain.last?.replayedAttemptID != nil && !originals.contains(where: { $0.installationID != nil }) {
                        throw DIssue(code: "workflow.issue.modelIdentityMismatch")
                    }
                    try Task.checkCancellation()
                    guard !isCancelling else { throw CancellationError() }
                    try service.beginQuickPlan(node: prepared.0, installationID: nil, originals: originals)
                } else {
                    try service.beginPlan()
                }
                let result = try await service.executeCall(
                    .init(node: prepared.0, stepID: attemptID, inputs: prepared.2), submittedModel: captured)
                stopRequestID = nil
                guard case .outputs(let values) = result, let raw = values["raw"]?.asset ?? values["output"]?.asset else { throw DIssue(code: "chat.error.missingPublishedText") }
                executionPhase = .saving
                try await finishAttempt(sessionID: sessionID, attemptID: attemptID, reference: raw)
                phase = state.sessions.first(where: { $0.id == sessionID })?.attempts.first(where: { $0.id == attemptID })?.response?.finishReason == .length
                    ? "Length limit · partial answer kept" : "Completed"
                executionPhase = .saving
                try await flush()
            } catch {
                stopRequestID = nil
                if services?.hasPendingSaves == true { pendingSaveAttemptID = attemptID }
                if let si = state.sessions.firstIndex(where: { $0.id == sessionID }),
                   let ai = state.sessions[si].attempts.firstIndex(where: { $0.id == attemptID }) {
                    state.sessions[si].attempts[ai].executionRecords = services?.executionRecords(for: attemptID)
                    let refs = (try? await store.workflowAssets(forStepID: attemptID)) ?? []
                    if let raw = (error as? WorkflowOutputValidationFailure)?.raw ?? refs.last, let content = try? await store.workflowLanguageContent(raw) {
                        state.sessions[si].attempts[ai].output = raw
                        state.sessions[si].attempts[ai].response = content.response
                        state.sessions[si].attempts[ai].rawText = content.rawText
                        state.sessions[si].attempts[ai].languageEnd = (error as? WorkflowOutputValidationFailure)?.end ?? content.end
                    }
                    state.sessions[si].attempts[ai].status = state.sessions[si].attempts[ai].rawText.isEmpty && error is CancellationError ? .cancelled : state.sessions[si].attempts[ai].settledContentStatus
                    state.sessions[si].attempts[ai].issue = error.localizedDescription; state.sessions[si].attempts[ai].issueCode = ChatToolIssue.code(error); state.sessions[si].attempts[ai].issueArguments = ChatToolIssue.arguments(error)
                    changed()
                }
                self.error = error is CancellationError ? nil : error.localizedDescription; self.errorCode = error is CancellationError ? nil : ChatToolIssue.code(error); self.errorArguments = ChatToolIssue.arguments(error)
                let terminalEnd = services?.retainedLanguageContent(stepID: attemptID)?.end
                phase = terminalEnd?.cause == .length ? "Length limit · partial answer kept" : error is CancellationError || terminalEnd?.cause == .stopped ? "已停止" : "生成失败"
                executionPhase = terminalEnd?.cause == .stopped || error is CancellationError ? .stopped : .failed
                do { try await flush() } catch { saveIssue = error.localizedDescription; saveIssueCode = ChatToolIssue.code(error); saveIssueArguments = ChatToolIssue.arguments(error) }
            }
        }
    }
    private func finishAttempt(sessionID: UUID, attemptID: UUID, reference: WorkflowAssetReference) async throws {
        guard let si = state.sessions.firstIndex(where: { $0.id == sessionID }),
              let ai = state.sessions[si].attempts.firstIndex(where: { $0.id == attemptID }) else { throw DIssue(code: "chat.error.missingAttempt") }
        let response = try await services?.readLanguageResponse(reference)
        state.sessions[si].attempts[ai].executionRecords = services?.executionRecords(for: attemptID)
        let raw = try await store.workflowText(reference)
        state.sessions[si].attempts[ai].output = reference
        state.sessions[si].attempts[ai].response = response ?? TextResponse(rawText: raw, finalText: raw, finishReason: .stop)
        state.sessions[si].attempts[ai].rawText = raw
        state.sessions[si].attempts[ai].languageEnd = try await store.workflowLanguageContent(reference).end
        if let response = state.sessions[si].attempts[ai].response {
            state.sessions[si].attempts[ai].status = response.finishReason == .stop && response.toolCalls.isEmpty ? .completed : .partial
        }
        changed()
    }
    /// Project shutdown owns all chat activities. The composer Stop only cancels generation.
    public func cancelAll() async {
        assistanceCancelled = true
        let auxiliaryStop = Task { await cancelAssistance() }
        rerankCancelled = true
        let rerankStop = Task { await cancelKnowledgeRerank() }
        toolTask?.cancel(); mcpConnectionTask?.cancel()
        let mcpStop = Task { await disconnectMCP() }
        speechTask?.cancel(); speechService?.cancelTranscription(); speechService?.stopSpeech()
        // Signal every owner before waiting for a possibly slow tool drain.
        await cancel()
        _ = try? await toolTask?.value
        await cancelSpeechTranscription()
        await speechService?.stopSpeechAndWait()
        await mcpStop.value
        await auxiliaryStop.value
        await rerankStop.value
    }

    /// Record the button's intent before yielding. Only the captured run may receive the signal.
    @discardableResult public func requestStop(for requestID: UUID) -> Bool {
        guard requestID == stopRequestID, !isCancelling else { return false }
        isCancelling = true
        if mediaRunID == requestID { executionPhase = .stopping; toolTask?.cancel(); return true }
        thoughtPreview.text = ""
        if preparingSendSessionID != nil, runTask == nil {
            preparingSendCancelled = true
            if activeToolIsAutomatic, activeToolSessionID == preparingSendSessionID { toolTask?.cancel() }
            return true
        }
        if executionPhase != .saving {
            phase = "正在取消并释放资源…"; executionPhase = .stopping
        }
        if let services {
            stopSignal = Task { [weak self] in
                guard self?.stopRequestID == requestID else { return }
                await services.cancel()
            }
        }
        return true
    }
    public func cancel() async {
        if let id = stopRequestID { requestStop(for: id) }
        if mediaRunID != nil, let task = toolTask { _ = try? await task.value; return }
        if preparingSendSessionID != nil, runTask == nil {
            // Register before yielding. A later generation belongs to a new request.
            await withCheckedContinuation { preparationWaiters.append($0) }
            return
        }
        guard let task = runTask else { return }
        // Every caller waits for the same run, even when the signal was already sent.
        await stopSignal?.value
        await task.value
    }
    public func waitForCompletion() async {
        if mediaRunID != nil, let task = toolTask { _ = try? await task.value; return }
        await runTask?.value
    }
    public func retrySave() async {
        guard !exportingRecovery, !isRunning, pendingSaveAttemptID != nil || saveIssue != nil else { return }
        if let retry = mediaRetry {
            guard !isBusy, !isDiscarding, retry.call.stepID == pendingSaveAttemptID, retry.service.store === store else { return }
            isRunning = true
            defer { isRunning = false }
            do {
                let values = try await retry.service.retryQuickPublications(retry.call)
                try finishMedia(values, owner: retry.owner, id: retry.call.stepID)
                pendingSaveAttemptID = nil; mediaRetry = nil
                try await flush()
            } catch {
                guard mediaRetry != nil else { return } // flush() owns sidecar failures.
                if !retry.service.hasPendingPublication(stepID: retry.call.stepID),
                   let si = state.sessions.firstIndex(where: { $0.id == retry.owner }),
                   let ai = state.sessions[si].toolActivities?.firstIndex(where: { $0.id == retry.call.stepID }) {
                    state.sessions[si].toolActivities?[ai].status = error is CancellationError ? .cancelled : .failed
                    state.sessions[si].toolActivities?[ai].issue = error.localizedDescription
                    state.sessions[si].toolActivities?[ai].issueCode = ChatToolIssue.code(error)
                    state.sessions[si].toolActivities?[ai].issueArguments = ChatToolIssue.arguments(error)
                    state.sessions[si].toolActivities?[ai].endedAt = Date()
                    pendingSaveAttemptID = nil
                    mediaRetry = nil
                    changed()
                    try? await flush()
                } else {
                    saveIssue = error.localizedDescription; saveIssueCode = ChatToolIssue.code(error)
                    saveIssueArguments = ChatToolIssue.arguments(error)
                }
            }
            return
        }
        let hadPendingPublication = pendingSaveAttemptID != nil
        do {
            if let id = pendingSaveAttemptID {
                guard let session = state.sessions.first(where: { $0.attempts.contains(where: { $0.id == id }) }),
                      let attempt = session.attempts.first(where: { $0.id == id }), let services else {
                    throw DIssue(code: "chat.error.saveContextLost")
                }
                isRunning = true; defer { isRunning = false }
                let values = try await services.retryQuickPublications(.init(node: attempt.node, stepID: id, inputs: attempt.inputs))
                guard let raw = values["raw"]?.asset ?? values["output"]?.asset else {
                    throw DIssue(code: "chat.error.saveRecoveryMissingText")
                }
                try await finishAttempt(sessionID: session.id, attemptID: id, reference: raw)
                pendingSaveAttemptID = nil; self.services = nil
            }
            try await flush()
            if hadPendingPublication { error = nil }
        } catch {
            var terminalSaveFailure = false
            if let id = pendingSaveAttemptID, services?.hasPendingSaves != true {
                terminalSaveFailure = true
                if let si = state.sessions.firstIndex(where: { $0.attempts.contains(where: { $0.id == id }) }),
                   let ai = state.sessions[si].attempts.firstIndex(where: { $0.id == id }) {
                    let refs = (try? await store.workflowAssets(forStepID: id)) ?? []
                    if let raw = (error as? WorkflowOutputValidationFailure)?.raw ?? refs.last, let content = try? await store.workflowLanguageContent(raw) {
                        state.sessions[si].attempts[ai].output = raw
                        state.sessions[si].attempts[ai].response = content.response
                        state.sessions[si].attempts[ai].rawText = content.rawText
                        state.sessions[si].attempts[ai].languageEnd = (error as? WorkflowOutputValidationFailure)?.end ?? content.end
                    }
                    state.sessions[si].attempts[ai].status = state.sessions[si].attempts[ai].settledContentStatus
                    state.sessions[si].attempts[ai].issue = error.localizedDescription; state.sessions[si].attempts[ai].issueCode = ChatToolIssue.code(error); state.sessions[si].attempts[ai].issueArguments = ChatToolIssue.arguments(error)
                    changed()
                }
                pendingSaveAttemptID = nil; services = nil
                do { try await flush(); saveIssue = nil }
                catch { saveIssue = error.localizedDescription; saveIssueCode = ChatToolIssue.code(error); saveIssueArguments = ChatToolIssue.arguments(error) }
            }
            if !terminalSaveFailure { saveIssue = error.localizedDescription; saveIssueCode = ChatToolIssue.code(error); saveIssueArguments = ChatToolIssue.arguments(error) }
            self.error = error.localizedDescription; self.errorCode = ChatToolIssue.code(error); self.errorArguments = ChatToolIssue.arguments(error)
        }
    }
    public func prepareForTermination(discardEdits: Bool = false) async throws {
        guard isLoaded else { return }
        guard !isBusy, pendingSaveAttemptID == nil, pendingAssistanceSaveID == nil, pendingKnowledgeRerankSaveID == nil else { throw DIssue(code: "chat.error.chatStillBusy") }
        if !discardEdits { try await flush() }
    }
}

extension ChatController {
    func setMediaRunning(_ id: UUID?) {
        mediaRunID = id
        stopRequestID = id
        isRunning = id != nil
        isCancelling = false
        showingReasoning = false
        if id != nil { executionActivity = nil; executionPhase = .preparing }
    }

    func bindMediaProgress(_ service: WorkflowServices, id: UUID) {
        executionActivity = service.activity
        service.progressEvent = { [weak self] message in
            guard let self, self.mediaRunID == id, !self.isCancelling || message.code == "savingResult" else { return }
            self.executionPhase = .updated(by: message.code, previous: self.executionPhase, cancelling: self.isCancelling)
        }
    }

    func retainMedia(_ service: WorkflowServices, owner: UUID, call: WorkflowExecutionContext) {
        mediaRetry = (owner, call, service)
        pendingSaveAttemptID = call.stepID
    }
}
