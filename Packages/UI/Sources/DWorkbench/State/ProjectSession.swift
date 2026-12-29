import DInference
import Foundation
import Observation

public enum ProjectSwitchDecision: Sendable { case save, discard, cancel }

public enum ProjectCloseDecision: Sendable {
    case wait, cancel, keepOpen
}

/// The application owns jobs, including while their views are absent.
/// Only the composition root constructs an inference implementation.
@MainActor @Observable
public final class ProjectSession {
    isolated deinit { modelObservation?.cancel() }
    /// Supplied by the UI for new system-owned names only; persisted names are untouched.
    @ObservationIgnored public var creationText: @MainActor (String, String) -> String = { _, fallback in fallback }
    var creationNames: ProjectCreationNames { .init(text: creationText) }
    public private(set) var manifest: ProjectManifest?
    public private(set) var projectURL: URL?
    /// Quick records restored with a named project keep that project instance as owner.
    public private(set) var projectQuick: QuickGenerationController?
    public internal(set) var chat: ChatController?
    public private(set) var modelName: String?
    public private(set) var selectedModelID: ModelID?
    public private(set) var imageProfile: ImageModelProfile = .flux2Klein
    private(set) var selectedModelReady = false
    public private(set) var modelStatus = "请选择已安装的 FLUX.2 Klein 4B q8 模型文件夹。" { didSet { modelStatusCode = nil } }
    public private(set) var modelStatusCode: String? = "state.status.chooseKlein"
    let imageDraft = ProjectImageDraft()
    public internal(set) var referenceImageAssetID: UUID? {
        get { imageDraft.value.referenceImageAssetID }
        set { imageDraft.value.referenceImageAssetID = newValue; scheduleDraftSave() }
    }
    @ObservationIgnored private(set) var imageAdmissions: [UUID: Task<Void, Never>] = [:]
    var parameterEditingErrors: [CreatorMode: String] = [:]
    public internal(set) var selectedAssetID: UUID?
    public internal(set) var showingAllArtworks = false
    /// Hosts can keep inspection/comparison stable while new results are published.
    public var automaticResultSelectionEnabled = true {
        didSet { selectionVersion &+= 1 }
    }
    public var errorMessage: String? { didSet { errorCode = nil; errorArguments = [:] } }
    public internal(set) var errorCode: String?
    public internal(set) var errorArguments: [String: String] = [:]
    public func reportIssue(_ issue: DIssue) {
        errorMessage = issue.reason; errorCode = issue.code; errorArguments = issue.arguments ?? [:]
    }
    public internal(set) var isChangingProject = false
    public internal(set) var phases: [UUID: String] = [:]
    public internal(set) var phaseCodes: [UUID: String] = [:]
    public internal(set) var progress: [UUID: Double] = [:]
    public internal(set) var liveStates: [UUID: JobState] = [:]
    public internal(set) var assetURLs: [UUID: URL] = [:]
    public internal(set) var activeJobIDs: Set<UUID> = []
    public internal(set) var workflow: WorkflowController?
    public internal(set) var workflowOpeningID = UUID()
    #if DEBUG
    @ObservationIgnored public internal(set) var finderFrameRequest: UUID?
    public func recordFinderCanvasDraw(request: UUID, opening: UUID) {
        guard finderFrameRequest == request, workflowOpeningID == opening else { return }
        finderFrameRequest = nil
        FinderOpenTiming.record("canvas-first-draw", request: request)
    }
    #endif
    public internal(set) var isOpeningWorkflow = false
    public internal(set) var workflowOpenIssue: DIssue?
    let textBinding = ProjectTextBinding()
    public var text: ProjectTextController? { textBinding.controller }
    public internal(set) var pitchResult: PitchAnalysisResult?
    public internal(set) var pitchResultAssetID: UUID?
    public internal(set) var pitchStatus: String? { didSet { pitchStatusCode = nil; pitchStatusArguments = [:] } }
    public internal(set) var pitchStatusCode: String?
    public internal(set) var pitchStatusArguments: [String: String] = [:]
    @ObservationIgnored var pitchAdmissions: [UUID: Task<Void, Never>] = [:]
    public var hasPitchEngine: Bool { session?.pitchBackendID != nil }
    public var pitchModelIdentity: String {
        let choices = Set(explicitModelChoices.lazy.filter { $0.kind == .pitch }.map(\.id))
        if choices.count == 1, let choice = choices.first,
           DeclaredModel.availability[choice] == true { return choice }
        return session?.pitchModel.map { "pitch:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
    }
    @ObservationIgnored var pitchRunBindings: [UUID: WorkflowModelBinding] = [:]
    public internal(set) var audio: ProjectAudioController?
    public private(set) var videoModelStatus = "选择已准备的 Wan2.1 T2V-1.3B 模型" { didSet { videoModelStatusCode = nil } }
    public private(set) var videoModelStatusCode: String? = "state.status.chooseWan"
    public internal(set) var videoPreviewURL: URL?
    public internal(set) var videoPreviewIdentity = UUID()
    public var videoCapability: VideoExecutionCapability { session?.videoCapability ?? .wan21 }
    public var defaultMemoryBudgetBytes: UInt64 { session?.defaultMemoryBudgetBytes ?? 12 * 1024 * 1024 * 1024 }
    @ObservationIgnored private(set) var videoModelLease: LocationAccess.Lease?
    @ObservationIgnored private(set) var videoReference: ModelReference?
    public private(set) var musicModelStatusCode: String? = "state.status.chooseMRT"
    private var stableAudioModelStatus = "选择已安装的本地声音模型" { didSet { stableAudioModelStatusCode = nil } }
    public private(set) var stableAudioModelStatusCode: String? = "state.status.chooseAudio"
    @ObservationIgnored var playbackDocumentID: UUID?
    public let audioCreationTransport: AudioTransport
    let recordings = ProjectRecordings()
    public var workflowRecordingNodeID: UUID? { recordings.workflowRecordingNodeID }
    public var chatRecordingSessionID: UUID? { recordings.chatRecordingSessionID }
    public internal(set) var workflowPreviewReference: WorkflowAssetReference?
    @ObservationIgnored var workflowPreviewRequestID: UUID?
    @ObservationIgnored private var audioModelLease: LocationAccess.Lease?
    @ObservationIgnored private var audioReference: ModelReference?
    @ObservationIgnored private(set) var musicModelLease: LocationAccess.Lease?
    @ObservationIgnored private(set) var musicReference: ModelReference?
    public internal(set) var textModelState: TextModelProfiles.Status = .choose
    public var textModelStatus: String { textModelState.description }
    var isTextWorking: Bool { text?.editor.isRunning == true || text?.isRecordingRewrite == true }
    public internal(set) var isRegisteringTextModel = false
    public internal(set) var creatorMode: CreatorMode = .image
    public private(set) var navigationEpoch: UInt64 = 0
    func advanceNavigation() { navigationEpoch &+= 1 }
    var lastDocuments: [CreatorMode: UUID] = [:]
    let recents: ProjectRecents
    public var recentProjects: [RecentProject] { recents.recentProjects }
    public var hasLegacyRecentProject: Bool { recents.lastBookmark != nil }
    var isInternalWorkspace = false
    @ObservationIgnored var textReference: ModelReference?
    @ObservationIgnored var textModelLease: LocationAccess.Lease?
    @ObservationIgnored private let factory: @Sendable (URL) async throws -> WorkbenchSession
    @ObservationIgnored let closeDecision: @MainActor @Sendable () async -> ProjectCloseDecision
    @ObservationIgnored public let modelLibrary: ModelLibrary?
    @ObservationIgnored let settings: UserDefaults
    @ObservationIgnored let audioEnabled: Bool
    @ObservationIgnored let audioRecordingEnabled: Bool
    @ObservationIgnored let injectedAudioTransport: AudioTransport?
    @ObservationIgnored let access = LocationAccess()
    @ObservationIgnored private var workflowDestinationLease: LocationAccess.Lease?
    @ObservationIgnored var projectLease: LocationAccess.Lease?
    @ObservationIgnored private(set) var modelLease: LocationAccess.Lease?
    @ObservationIgnored var usageLeases: [UUID: ModelUsageLease] = [:]
    @ObservationIgnored var store: ProjectStore?
    @ObservationIgnored private(set) var session: WorkbenchSession?
    @ObservationIgnored var workflowOpenTask: (
        id: UUID, task: Task<Void, Never>, collectionWrite: Task<ProjectManifest, Never>?
    )?
    @ObservationIgnored var workflowCloseWaiter: CheckedContinuation<Void, Never>?
    #if DEBUG
    @ObservationIgnored var loadWorkflowController: @MainActor (WorkflowController) async throws -> Void = { controller in
        await controller.load()
    }
    #endif
    @ObservationIgnored var handles: [UUID: InferenceRun] = [:]
    @ObservationIgnored var workers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var cancellationRequests: Set<UUID> = []
    @ObservationIgnored var pendingSaves: [UUID: RunOutcome] = [:]
    @ObservationIgnored var poller: Task<Void, Never>?
    @ObservationIgnored private var modelObservation: Task<Void, Never>?
    @ObservationIgnored var selectionWriteTail: Task<Void, Never>?
    @ObservationIgnored var metadataWriteTail: Task<Void, Never>?
    @ObservationIgnored private(set) var selectionVersion: UInt64 = 0
    func advanceSelectionVersion() { selectionVersion &+= 1 }
    @ObservationIgnored private(set) var selectedModelRevision: String?
    @ObservationIgnored var admissionTail: Task<Void, Never>?
    @ObservationIgnored var closePending = false {
        didSet {
            guard !closePending else { return }
            let reader = workflowCloseWaiter
            workflowCloseWaiter = nil
            reader?.resume()
        }
    }
    private static let modelBookmarkKey = "workbench.modelBookmark.v1"
    private static let selectedModelKey = "workbench.selectedModelID.v1"

    public init(sessionFactory: @escaping @Sendable (URL) async throws -> WorkbenchSession,
                settings: UserDefaults = .standard,
                modelLibrary: ModelLibrary? = nil,
                audioEnabled: Bool = false,
                audioRecordingEnabled: Bool = false,
                audioTransport: AudioTransport? = nil,
                audioCreationTransport: AudioTransport? = nil,
                closeDecision: @escaping @MainActor @Sendable () async -> ProjectCloseDecision = { .keepOpen }) {
        self.closeDecision = closeDecision
        self.factory = sessionFactory
        self.settings = settings
        recents = ProjectRecents(settings: settings)
        self.modelLibrary = modelLibrary
        self.audioEnabled = audioEnabled
        self.audioRecordingEnabled = audioRecordingEnabled
        self.injectedAudioTransport = audioTransport
        self.audioCreationTransport = audioCreationTransport ?? AudioTransport(recordingEnabled: false)
        if modelLibrary != nil { modelStatus = "请在模型库中安装或选择可用模型。"; modelStatusCode = "state.status.chooseLibrary" }
    }

    func relocateOpenProject(_ previousStore: ProjectStore, lease: LocationAccess.Lease) async -> UUID? {
        // Workflow services retain the Store/runtime that owns their saved and pending
        // results. Replacing only the audio controller would leave a usable-looking
        // workflow attached to closed file descriptors and an obsolete runtime.
        guard workflow == nil, workflowOpenTask == nil, !recordings.hasWorkflowCapture, projectQuick == nil, chat == nil else {
            await access.release(lease)
            reportIssue(DIssue(code: "state.notice.relocateWorkflowHeld"))
            return nil
        }
        guard !isRegisteringTextModel, text?.hasPendingCandidate != true,
              await prepareOwnedAudioNavigation(), await drainForClose() else {
            audio?.resumeAdmissions()
            await access.release(lease)
            reportIssue(DIssue(code: "state.notice.relocatePendingModelOrText"))
            return nil
        }
        stopVideoPreview()
        audioCreationTransport.stopPlayback()
        let previousURL = projectURL
        do {
            let replacement = try await factory(lease.url.appendingPathComponent("Tasks", isDirectory: true))
            let relocated = try await previousStore.relocated(to: lease.url)
            let previousSession = session
            store = relocated
            modelReadinessGeneration = UUID()
            explicitModelChecking = []
            session = replacement
            projectURL = lease.url
            assetURLs = [:]
            manifest = await relocated.snapshot()
            installAudioController(for: relocated)
            if let backendID = replacement.textBackendID {
                text?.rebind(engine: replacement.engine, backendID: backendID)
            }
            await previousSession?.shutdown()
            // A moved old backend may still own unpublished temporary files. Its path checks
            // deliberately prevent deletion there; leaving those files is safer than guessing.
            await access.release(projectLease)
            projectLease = lease
            await rememberProject()
            if let previousURL {
                for (id, outcome) in pendingSaves {
                    guard case .completed(let result) = outcome else { continue }
                    let prefix = previousURL.path + "/"
                    let artifacts = result.artifacts.map { artifact in
                        let url = artifact.url.path.hasPrefix(prefix)
                            ? lease.url.appendingPathComponent(String(artifact.url.path.dropFirst(prefix.count)))
                            : artifact.url
                        return ArtifactReference(url: url, mediaType: artifact.mediaType)
                    }
                    pendingSaves[id] = .completed(InferenceResult(artifacts: artifacts, metadata: result.metadata))
                }
            }
            try await flushDraft(to: relocated)
            for (id, outcome) in pendingSaves {
                try await persist(id: id, outcome: outcome, store: relocated)
                pendingSaves.removeValue(forKey: id)
                phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id)
                liveStates.removeValue(forKey: id)
            }
            applyManifest(try await relocated.recoverPublishedArtifacts(names: creationNames))
            await refreshAssets()
            if let audio, let documentID = activeDocumentID, activeDocument?.kind == .audio {
                _ = await audio.refreshInspection(contextID: audio.contextID, documentID: documentID)
            }
            return completeProjectOpening(relocated, lease: lease)
        } catch {
            audio?.resumeAdmissions()
            if projectLease?.id != lease.id { await access.release(lease) }
            report(error, context: "重新定位尚未完成；作品与记录已保留，请检查所选位置后重试", contextCode: "state.context.relocationIncomplete")
            if store !== previousStore { advanceWorkflowOpening() }
            return nil
        }
    }

    func activate(_ candidate: ProjectStore, lease: LocationAccess.Lease) async throws {
        // The automatic workspace captures legacy membership before Quick can
        // publish. A named project initializes its collection on workflow demand.
        if isInternalWorkspace, !isTemporaryChatWorkspace {
            let state = try await candidate.workflowState()
            // Opening an existing collection already verified its snapshot. Only
            // initialization needs a second, write-time check inside the store.
            if state.readOnlyReason == nil, state.archive?.assetCollection == nil {
                _ = try await candidate.initializeAssetCollection()
            }
        }
        let createdSession = try await factory(candidate.artifactDirectory)
        textBinding.detach()
        playbackDocumentID = nil
        projectQuick = nil
        chat = nil
        modelReadinessGeneration = UUID()
        explicitModelChoices = []
        workflowInstallations = [:]; preferredInstallations = [:]
        explicitModelReadiness = [:]
        explicitModelIssues = [:]; explicitModelIssueCodes = [:]; explicitModelIssueArguments = [:]
        explicitModelChecking = []
        modelAvailabilityObservations = [:]
        unboundModelAvailabilityObservations = [:]
        store = candidate
        session = createdSession
        projectLease = lease
        projectURL = lease.url
        manifest = await candidate.snapshot()
        if !isTemporaryChatWorkspace, let owner = createdSession.artifactStore, owner !== candidate {
            do { manifest = try await candidate.recoverSharedRuntimeArtifacts(from: owner, names: creationNames) }
            catch { reportIssue(DIssue(code: "state.notice.sharedResultRecoveryPending", arguments: DIssue.causeArguments(for: error), diagnosticCause: error.localizedDescription)) }
        }
        let restoredChat = makeChatController(store: candidate)
        await restoredChat.load()
        if isInternalWorkspace || restoredChat.error != nil || !restoredChat.state.sessions.isEmpty {
            chat = restoredChat
        }
        if !isInternalWorkspace {
            // Absence remains absence. A rejected sidecar stays visible/read-only rather
            // than becoming an empty editable replacement or a global Quick workspace.
            let restoredQuick = QuickGenerationController(store: candidate, ownsAdmittedBatch: { [weak self] in self?.store === candidate }, allowsSubmission: { [weak self] in
                guard let self else { return false }
                return self.store === candidate && !self.closePending && !self.isChangingProject
            }) { [weak self] in
                guard let self, self.store === candidate else {
                    throw DIssue(code: "state.failure.quickDraftProjectClosedOrChanged")
                }
                return try self.makeExplicitOperationServices(allowDrainingQuick: self.projectQuick?.isRunning == true)
            }
            restoredQuick.creationText = { [weak self] key, fallback in self?.creationText(key, fallback) ?? fallback }
            await restoredQuick.load()
            if restoredQuick.error != nil || !restoredQuick.state.drafts.isEmpty || !restoredQuick.state.runs.isEmpty
                || restoredChat.error != nil || !restoredChat.state.sessions.isEmpty {
                projectQuick = restoredQuick
                // An existing named Quick workspace can begin its first chat.
                // Retain the loaded owner; loading an absent sidecar does not write it.
                chat = restoredChat
            }
        }
        lastDocuments = [:]
        await rememberProject()
        installAudioController(for: candidate)
        showingAllArtworks = false
        automaticResultSelectionEnabled = true
        loadActiveDocument()
        await refreshAssets()
        if modelLibrary?.indexFailure != nil {
            modelStatus = "Model index unavailable."
            modelStatusCode = "model.library.indexUnavailable"
            return
        }
        await restoreModelSelection(using: createdSession)
        if let bookmark = settings.data(forKey: "workbench.textModelBookmark.v1"), createdSession.validateTextModel != nil {
            do {
                let lease = try await access.restore(bookmark)
                do {
                    textReference = try await createdSession.validateTextModel?(lease.url)
                    textModelLease = lease
                    settings.set(lease.bookmark, forKey: "workbench.textModelBookmark.v1")
                    textModelState = (try? TextModelProfiles.modelStatus(for: textReference)) ?? .unregistered
                } catch { await access.release(lease); throw error }
            } catch { textModelState = .unavailable }
        }
        if let bookmark = settings.data(forKey: "workbench.audioModelBookmark.v1"),
           let validate = createdSession.validateAudioModel {
            do {
                let lease = try await access.restore(bookmark)
                do {
                    audioReference = try await validate(lease.url)
                    audioModelLease = lease
                    settings.set(lease.bookmark, forKey: "workbench.audioModelBookmark.v1")
                    stableAudioModelStatus = "本地声音模型已恢复并校验"; stableAudioModelStatusCode = "state.status.audioRestored"
                } catch { await access.release(lease); throw error }
            } catch { stableAudioModelStatus = "声音模型暂不可用，请重新选择原模型文件夹"; stableAudioModelStatusCode = "state.status.audioUnavailable" }
        } else if createdSession.audioBackendID == nil {
            stableAudioModelStatus = "本地声音引擎尚未配置；已有作品仍可查看和导出"; stableAudioModelStatusCode = "state.status.audioEngineMissing"
        }
        if let bookmark = settings.data(forKey: "workbench.musicModelBookmark.v1"),
           let validate = createdSession.validateMusicModel {
            do {
                let lease = try await access.restore(bookmark)
                do {
                    musicReference = try await validate(lease.url)
                    musicModelLease = lease
                    settings.set(lease.bookmark, forKey: "workbench.musicModelBookmark.v1")
                    musicModelStatusCode = "state.status.musicRestored"
                } catch { await access.release(lease); throw error }
            } catch { musicModelStatusCode = "state.status.musicUnavailable" }
        } else if createdSession.musicBackendID == nil {
            musicModelStatusCode = "state.status.musicEngineMissing"
        }
        if let bookmark = settings.data(forKey: "workbench.videoModelBookmark.v1"),
           let validate = createdSession.validateVideoModel {
            do {
                let lease = try await access.restore(bookmark)
                do {
                    videoReference = try await validate(lease.url)
                    videoModelLease = lease
                    settings.set(lease.bookmark, forKey: "workbench.videoModelBookmark.v1")
                    videoModelStatus = "Wan2.1 视频模型已恢复并校验 · BF16/FP32 · 无音轨"; videoModelStatusCode = "state.status.wanRestored"
                } catch { await access.release(lease); throw error }
            } catch { videoModelStatus = "视频模型暂不可用，请重新选择原模型文件夹"; videoModelStatusCode = "state.status.videoUnavailable" }
        } else if createdSession.videoBackendID == nil {
            videoModelStatus = "本地视频引擎尚未配置；已有视频仍可预览和导出"; videoModelStatusCode = "state.status.videoEngineMissing"
        }
    }

    public internal(set) var temporaryChatSession: ProjectSession?
    public internal(set) var isTemporaryChatWorkspace = false
    @ObservationIgnored var temporaryChatStorage: ChatTemporaryStorage?
    @ObservationIgnored var changingTemporaryChat = false
    public var personalChatOwner: (@MainActor () -> ChatController?)?
    public func enableProjectQuick() async {
        guard !isInternalWorkspace, projectQuick == nil, let candidate = store, !isChangingProject, !closePending else { return }
        let controller = QuickGenerationController(store: candidate, ownsAdmittedBatch: { [weak self] in self?.store === candidate }, allowsSubmission: { [weak self] in
            guard let self else { return false }
            return self.store === candidate && !self.closePending && !self.isChangingProject
        }) { [weak self] in
            guard let self, self.store === candidate else { throw DIssue(code: "state.failure.quickDraftProjectClosedOrChanged") }
            return try self.makeExplicitOperationServices(allowDrainingQuick: self.projectQuick?.isRunning == true)
        }
        controller.creationText = { [weak self] key, fallback in self?.creationText(key, fallback) ?? fallback }
        await controller.load()
        guard store === candidate, !isChangingProject, !closePending else { return }
        projectQuick = controller
        if chat == nil {
            let restored = makeChatController(store: candidate)
            await restored.load()
            guard store === candidate, !isChangingProject, !closePending else { return }
            chat = restored
        }
    }

    public enum ExportLocation: Sendable, Equatable {
        case unset, remembered(String), invalid(String)
    }
    private struct LocalExportGrant: Codable {
        let name: String
        let identity: String
        let bookmark: Data
    }
    public private(set) var exportLocation: ExportLocation = .unset
    public enum ExportInvalidReason: Sendable, Equatable {
        case unreadableGrant, accessUnavailable, differentDirectory, notWritable
    }
    public struct ExportAccess: Sendable, Equatable {
        public let saved: ExportLocation
        public let invalidReason: ExportInvalidReason?
        public let activeName: String?
        public let activeIsTemporary: Bool
        public let activeInvalidReason: ExportInvalidReason?
        public let version: UUID?
    }
    public var exportAccess: ExportAccess {
        let name = workflow?.services.destination?.lastPathComponent
        return .init(saved: exportLocation, invalidReason: invalidExportReason,
                     activeName: name?.isEmpty == false ? name : nil,
                     activeIsTemporary: activeIsTemporary, activeInvalidReason: activeInvalidReason, version: workflow?.destinationVersion)
    }
    public struct ExportSuggestion: Sendable, Equatable {
        public enum Status: Sendable { case unconfigured, panelHint, temporary, invalidName, unreadable, differentDirectory, notWritable, exhausted, available, stale }
        public let status: Status
        public let directory: URL?
        public let filename: String?
        public let originalExists: Bool?
        fileprivate var panelIntent: UUID?
        fileprivate var panelVersion: UUID?
        fileprivate var panelKey: String?
        public let ordinal: Int?
        init(_ status: Status, directory: URL? = nil, filename: String? = nil, originalExists: Bool? = nil, ordinal: Int? = nil) {
            self.ordinal = ordinal
            self.status = status
            self.directory = directory
            self.filename = filename
            self.originalExists = originalExists
        }
        public static func numberedCopy(_ first: String, number: Int) -> String {
            let url = URL(fileURLWithPath: first, isDirectory: false)
            let ext = url.pathExtension
            return url.deletingPathExtension().lastPathComponent + " (" + String(number) + ")" + (ext.isEmpty ? "" : "." + ext)
        }
    }

    public func suggestExport(filename: String, from source: ProjectStore) async -> ExportSuggestion {
        let intent = destinationIntent, version = exportAccess.version
        guard !Task.isCancelled, !closePending, !isChangingProject, store === source else { return .init(.stale) }
        guard let key = openedExportKey else { return .init(.unconfigured) }
        // A workflow-only destination is not a remembered Quick authorization.
        guard !activeIsTemporary else { return .init(.temporary) }
        guard let data = settings.data(forKey: key) else {
            guard !filename.isEmpty, filename != ".", filename != "..",
                  !filename.contains("/"), !filename.utf8.contains(0) else { return .init(.invalidName) }
            let previous = lastPanelExport
            guard previous == nil || key == exportKey else { return .init(.stale) }
            let number = previous?.base == filename ? (previous?.ordinal ?? 0) + 1 : 1
            var suggestion = ExportSuggestion(previous == nil ? .unconfigured : .panelHint,
                directory: previous?.directory,
                filename: number > 1 ? ExportSuggestion.numberedCopy(filename, number: number) : nil,
                ordinal: number > 1 ? number : nil)
            suggestion.panelIntent = intent
            suggestion.panelVersion = version
            suggestion.panelKey = key
            return suggestion
        }
        guard let grant = try? JSONDecoder().decode(LocalExportGrant.self, from: data) else { return .init(.unreadable) }
        if let active = workflow?.services.destinationIdentity, active != grant.identity { return .init(.differentDirectory) }
        let result = await access.suggestExport(filename, bookmark: grant.bookmark, identity: grant.identity)
        guard !Task.isCancelled, !closePending, !isChangingProject, store === source, openedExportKey == key,
              intent == destinationIntent, exportAccess.version == version, settings.data(forKey: key) == data,
              await source.confirmExportOwner(), store === source, destinationIntent == intent,
              openedExportKey == key, settings.data(forKey: key) == data, !Task.isCancelled, !closePending, !isChangingProject, exportAccess.version == version else { return .init(.stale) }
        return result
    }

    private var invalidExportReason: ExportInvalidReason?
    // The save panel grants a file, not its parent. This volatile hint can only
    // position another panel. No bookmark, sibling lookup or workflow authority.
    private struct PanelExport {
        let directory: URL
        let base: String
        let ordinal: Int
    }
    private var lastPanelExport: PanelExport?
    private var destinationIntent = UUID() {
        didSet { lastPanelExport = nil }
    }

    /// Call only after atomic, no-overwrite publication succeeded. Changing the
    /// destination, closing the project or forgetting a grant invalidates the ticket.
    public func noteSuccessfulPanelExport(_ url: URL, suggested base: String, ordinal: Int,
                                          suggestion: ExportSuggestion, from source: ProjectStore) {
        guard !Task.isCancelled, !isChangingProject, !closePending, store === source,
              let key = openedExportKey, key == suggestion.panelKey, key == exportKey,
              suggestion.panelIntent == destinationIntent, suggestion.panelVersion == exportAccess.version,
              !activeIsTemporary, settings.object(forKey: key) == nil, url.isFileURL,
              !base.isEmpty, !base.contains("/"), ordinal > 0, ordinal < Int.max else { return }
        let expected = ordinal == 1 ? base : ExportSuggestion.numberedCopy(base, number: ordinal)
        let directory = URL(fileURLWithPath: url.deletingLastPathComponent().path, isDirectory: true)
        // A manually changed name says nothing about occupation of the suggested name.
        lastPanelExport = PanelExport(directory: directory, base: base,
                                     ordinal: url.lastPathComponent == expected ? ordinal : 0)
    }
    private var activeIsTemporary = false
    private var activeInvalidReason: ExportInvalidReason?
    private var openedExportKey: String? {
        guard let id = manifest?.effectiveInstanceID, let entity = store?.openedDirectoryIdentity else { return nil }
        return "D.LocalExport.v1." + id.uuidString + "." + entity
    }
    private var exportKey: String? {
        guard let store, let instance = manifest?.effectiveInstanceID,
              let entity = try? WorkflowDirectoryIdentity.read(store.rootURL), entity == store.openedDirectoryIdentity else { return nil }
        return "D.LocalExport.v1." + instance.uuidString + "." + entity
    }
    func restoreWorkflowDestination(_ controller: WorkflowController) async {
        guard let key = exportKey, let data = settings.data(forKey: key) else { return }
        guard let saved = try? JSONDecoder().decode(LocalExportGrant.self, from: data) else {
            exportLocation = .invalid("")
            invalidExportReason = .unreadableGrant
            return
        }
        exportLocation = .invalid(saved.name)
        invalidExportReason = .accessUnavailable
        let token = destinationIntent
        guard let lease = try? await access.restore(saved.bookmark, requireCurrent: true) else { return }
        guard token == destinationIntent, workflow === controller, exportKey == key, !closePending,
              !controller.isRunning, !controller.isSaving,
              let currentIdentity = try? WorkflowDirectoryIdentity.read(lease.url) else {
            await access.release(lease)
            return
        }
        guard saved.identity == currentIdentity else {
            invalidExportReason = .differentDirectory
            await access.release(lease)
            return
        }
        guard WorkflowServices.canPublishExport(to: lease.url) else {
            invalidExportReason = .notWritable
            await access.release(lease)
            return
        }
        invalidExportReason = nil
        activeInvalidReason = nil; activeIsTemporary = false
        workflowDestinationLease = lease
        controller.setDestination(lease.url, verifiedIdentity: currentIdentity)
        exportLocation = .remembered(lease.url.lastPathComponent)
    }
    private nonisolated static func checkExportURL(_ url: URL, expected: String?) -> ExportInvalidReason? {
        guard let actual = try? WorkflowDirectoryIdentity.read(url) else { return .accessUnavailable }
        guard actual == expected else { return .differentDirectory }
        return WorkflowServices.canPublishExport(to: url) ? nil : .notWritable
    }

    /// Probe persisted access without changing the destination of the active operation.
    private func checkedSavedExport(_ data: Data?) async -> (ExportLocation, ExportInvalidReason?) {
        guard let data else { return (.unset, nil) }
        guard let grant = try? JSONDecoder().decode(LocalExportGrant.self, from: data) else {
            return (.invalid(""), .unreadableGrant)
        }
        guard let probe = try? await access.restore(grant.bookmark, requireCurrent: true) else {
            return (.invalid(grant.name), .accessUnavailable)
        }
        let failure = await Task.detached(priority: .userInitiated) {
            Self.checkExportURL(probe.url, expected: grant.identity)
        }.value
        await access.release(probe)
        if let failure { return (.invalid(grant.name), failure) }
        return (.remembered(probe.url.lastPathComponent), nil)
    }

    public func recheckWorkflowDestination() async {
        guard let controller = workflow, !controller.isRunning, !controller.isSaving,
              !isChangingProject, !closePending else { return }
        let intent = destinationIntent, version = controller.destinationVersion, key = openedExportKey
        let data = key.flatMap { settings.data(forKey: $0) }
        let lease = workflowDestinationLease, expected = controller.services.destinationIdentity
        let (saved, savedFailure) = await checkedSavedExport(data)
        let currentFailure = await Task.detached(priority: .userInitiated) {
            lease.flatMap { Self.checkExportURL($0.url, expected: expected) }
        }.value
        guard !Task.isCancelled, workflow === controller, intent == destinationIntent,
              version == controller.destinationVersion, !controller.isRunning, !controller.isSaving,
              !isChangingProject, !closePending, key == openedExportKey,
              data == key.flatMap({ settings.data(forKey: $0) }) else { return }
        exportLocation = saved; invalidExportReason = savedFailure
        guard let lease, controller.services.destination == lease.url else { return }
        var failure = currentFailure
        if !activeIsTemporary {
            if let currentFailure, let data, let grant = try? JSONDecoder().decode(LocalExportGrant.self, from: data),
               grant.identity == expected {
                exportLocation = .invalid(grant.name)
                invalidExportReason = currentFailure
            }
            if failure == nil {
                if let data, let grant = try? JSONDecoder().decode(LocalExportGrant.self, from: data) {
                    failure = grant.identity == expected ? savedFailure : .differentDirectory
                } else {
                    failure = savedFailure ?? .accessUnavailable
                }
            }
        }
        activeInvalidReason = failure
        guard failure != nil else { return }
        workflowDestinationLease = nil
        controller.clearDestination()
        await access.release(lease)
    }

    public func selectWorkflowDestination(at url: URL, remember: Bool = false) async {
        guard !Task.isCancelled, !isBusy, !isChangingProject, !closePending, let controller = workflow,
              controller.readOnlyReason == nil else { return }
        let token = UUID(), key = exportKey
        destinationIntent = token
        do {
            let lease = try await access.acquire(selected: url)
            guard !Task.isCancelled, workflow === controller, token == destinationIntent, !isBusy, !isChangingProject,
                  !closePending else { await access.release(lease); return }
            do {
                guard key != nil, exportKey == key else { throw LocationAccess.AccessError.unavailable }
                let identity = try WorkflowDirectoryIdentity.read(lease.url)
                guard WorkflowServices.canPublishExport(to: lease.url) else { throw LocationAccess.AccessError.unavailable }
                if remember {
                    guard let key else { throw LocationAccess.AccessError.unavailable }
                    let grant = LocalExportGrant(name: lease.url.lastPathComponent, identity: identity, bookmark: lease.bookmark)
                    let data = try JSONEncoder().encode(grant)
                    settings.set(data, forKey: key)
                    invalidExportReason = nil
                    exportLocation = .remembered(grant.name)
                }
                let previous = workflowDestinationLease
                activeIsTemporary = !remember; activeInvalidReason = nil
                workflowDestinationLease = lease
                controller.setDestination(lease.url, verifiedIdentity: identity)
                await access.release(previous)
            } catch { await access.release(lease); throw error }
        } catch {
            guard !Task.isCancelled, workflow === controller, token == destinationIntent else { return }
            report(error, context: "导出目录未能授权", contextCode: "state.context.exportFolderAccessFailed")
            if let errorMessage { controller.reportIssue(.init(errorMessage, code: errorCode, arguments: errorArguments)) }
        }
    }
    @discardableResult public func forgetWorkflowDestination() async -> Bool {
        func failed() -> Bool {
            reportIssue(DIssue("Could not forget the saved export folder.", code: "state.failure.forgetExportFailed"))
            return false
        }
        guard let key = openedExportKey, let controller = workflow, controller.services.store === store,
              !isChangingProject, !closePending else { return failed() }
        guard !isBusy else {
            reportIssue(DIssue("Wait until the current operation is complete.", code: "workflow.issue.cancelOrRecoverSave"))
            return false
        }
        destinationIntent = UUID()
        settings.removeObject(forKey: key)
        guard settings.object(forKey: key) == nil else { return failed() }
        invalidExportReason = nil
        exportLocation = .unset
        if activeIsTemporary {
            controller.savedDestinationChanged()
        } else {
            let previous = workflowDestinationLease
            workflowDestinationLease = nil
            activeInvalidReason = nil
            controller.clearDestination()
            await access.release(previous)
        }
        return true
    }

    var workflowInstallations: [String: [ModelID]] = [:]
    var preferredInstallations: [String: ModelID] = [:]
    var workflowPreferenceVersion = UUID()

    func resolveWorkflowModel(_ kind: WorkflowModelKind, identity: String, session: WorkbenchSession) async throws -> WorkflowModelBinding {
        guard !identity.isEmpty else { throw DIssue(code: "state.failure.installedModelRequiredForNode") }
        if let installation = try WorkflowModelBookmarks(settings: settings).installation(for: identity) {
            guard let library = modelLibrary else { throw DIssue(code: "state.failure.modelLibraryUnavailable") }
            return try await resolveInstalledWorkflowModel(installation, kind: kind, identity: identity, session: session, library: library)
        }
        if let library = modelLibrary,
           !(try WorkflowModelBookmarks(settings: settings).entries()).contains(where: { $0.identity == identity && $0.kind == kind }) {
            let matches = await library.snapshot().runnableResources(identity: identity)
            guard matches.count <= 1 else { throw DIssue("Multiple file records exist for this model.", code: "modelManagement.multipleFiles") }
            if let resource = matches.first {
                let binding = try await resolveInstalledWorkflowModel(resource.record.id, kind: kind, identity: identity, session: session, library: library)
                do { try await binding.validateLegacyReference(false); return binding }
                catch { await binding.release(); throw error }
            }
        }
        if let adapter = session.modelAdapters.first(where: { $0.kind == kind && $0.identity == identity }) {
            guard let entry = try WorkflowModelBookmarks(settings: settings).entries().first(where: { $0.identity == identity && $0.kind == kind }) else {
                throw DIssue(code: "state.failure.localModelDirectoryNotRegistered")
            }
            let lease = try await access.restore(entry.bookmark)
            do {
                let reference = try await adapter.validateModel(lease.url)
                try await modelLibrary?.checkKnownResourceRegistration(reference)
                guard reference.revision == adapter.modelRevision,
                      reference.directory.isFileURL,
                      reference.directory.standardizedFileURL == lease.url.standardizedFileURL,
                      CompiledTextRegistration.identity(identity)?.accepts(adapter) != false else { throw DIssue(code: "state.failure.fixedModelVersionIdentityMismatch") }
                let access = self.access
                return .init(identity: identity, reference: reference, backendID: adapter.backendID,
                    operationID: adapter.operationID, textCapability: adapter.textCapability, imageRecipe: adapter.imageRecipe,
                    release: { await access.release(lease) })
            } catch { await access.release(lease); throw error }
        }
        if kind == .pitch, session.pitchModel != nil {
            guard let ref = session.pitchModel, let backend = session.pitchBackendID,
                  identity == "pitch:" + (ref.revision ?? ref.directory.lastPathComponent) else {
                throw DIssue(code: "state.failure.exactPitchResourceNotPrepared")
            }
            return .init(identity: identity, reference: ref, backendID: backend)
        }
        if kind == .image, let library = modelLibrary {
            let records = await library.snapshot().records.filter { "image:" + $0.revision == identity }
            // Installation IDs stay private. Do not silently select among ambiguous copies.
            let installation = try WorkflowModelBookmarks(settings: settings).installation(for: identity)
            let selected = records.first { $0.id == installation }
            guard let record = selected ?? (installation == nil && records.count == 1 ? records.first : nil) else { throw DIssue(code: "state.failure.imageModelMissingOrAmbiguous") }
            return try await resolveInstalledWorkflowModel(record.id, kind: kind, identity: identity,
                                                           session: session, library: library)
        }
        let entries = try WorkflowModelBookmarks(settings: settings).entries()
        guard let entry = entries.first(where: { $0.identity == identity && $0.kind == kind }) else {
            throw DIssue(code: "state.failure.exactModelRegistrationOrAccessUnavailable")
        }
        let lease = try await access.restore(entry.bookmark)
        do {
            let reference: ModelReference
            let backend: String
            var videoRecipe: WorkflowVideoRecipe?
            if kind == .text {
                guard let validator = session.validateTextModel, let id = session.textBackendID else { throw DIssue(code: "state.failure.textImplementationNotInstalled") }
                reference = try await validator(lease.url); backend = id
            } else if kind == .music {
                guard let validate = session.validateMusicModel, let id = session.musicBackendID else { throw DIssue(code: "state.failure.mrt2ImplementationNotInstalled") }
                reference = try await validate(lease.url); backend = id
            } else if kind == .video {
                if let adapter = session.videoAdapters.first(where: { "video:" + $0.modelIdentity == identity }) {
                    reference = try await adapter.validateModel(lease.url); backend = adapter.backendID
                    videoRecipe = WorkflowVideoRecipe(profile: adapter.profile)
                } else {
                    guard let validate = session.validateVideoModel, let id = session.videoBackendID else { throw DIssue(code: "state.failure.videoImplementationNotInstalled") }
                    reference = try await validate(lease.url); backend = id
                }
            } else {
                try await session.validateModel(lease.url)
                reference = .init(directory: lease.url); backend = session.backendID
            }
            try await modelLibrary?.checkKnownResourceRegistration(reference)
            guard kind.rawValue + ":" + (reference.revision ?? lease.url.lastPathComponent) == identity else { throw DIssue(code: "state.failure.modelFilesFrozenIdentityMismatch") }
            let access = self.access
            return .init(identity: identity, reference: reference, backendID: backend,
                imageRecipe: kind == .image ? .klein(capability: session.imageCapability) : nil,
                videoRecipe: videoRecipe,
                release: { await access.release(lease) })
        } catch { await access.release(lease); throw error }
    }
    /// A selected installation owns the lease for every modality. Failure is not
    /// permission to fall back to a remembered directory or another copy.
    func resolveInstalledWorkflowModel(_ id: ModelID, kind: WorkflowModelKind, identity: String,
                                               session: WorkbenchSession, library: ModelLibrary) async throws -> WorkflowModelBinding {
        let entry = try await library.catalogEntry(for: id)
        let lease = try await library.acquire(id)
        do {
            let artifact = entry.directArtifactRevision
            let revision = artifact ?? lease.reference.revision
            guard artifact == nil || lease.reference.revision == entry.revision,
                  entry.matchesExecution(kind, revision, identity) else { throw DIssue(code: "state.failure.installationNodeModelIdentityMismatch") }
            let reference: ModelReference
            let backendID: String
            var operationID: String?, textCapability: TextExecutionCapability?, imageRecipe: WorkflowImageRecipe?, videoRecipe: WorkflowVideoRecipe?
            if let adapter = session.modelAdapters.first(where: { $0.identity == identity && $0.kind == kind }) {
                if let text = CompiledTextRegistration.identity(identity) {
                    guard text.matches(entry), text.accepts(adapter) else {
                        throw DIssue("Incompatible model", code: "workflow.issue.modelCapabilityMismatch")
                    }
                }
                if kind == .image {
                    guard entry.workflowIdentity == identity, entry.workflowProfileID == adapter.operationID else {
                        throw DIssue(code: "state.failure.installationNodeModelIdentityMismatch")
                    }
                }
                reference = try await adapter.validateModel(lease.reference.directory)
                guard reference.directory.isFileURL,
                      reference.directory.standardizedFileURL.path == lease.reference.directory.standardizedFileURL.path else {
                    throw DIssue(code: "state.failure.executionEngineInstallationVersionMismatch")
                }
                backendID = adapter.backendID; operationID = adapter.operationID
                textCapability = adapter.textCapability; imageRecipe = adapter.imageRecipe
            } else if kind == .text, entry.workflowProfileID == "d.model.language",
                      WorkflowModelRoutes.legacyTextOperations(identity: identity).contains("d.model.language"),
                      let validate = session.validateTextModel, let backend = session.textBackendID {
                reference = try await validate(lease.reference.directory); backendID = backend
                // The backend's existing typed contract admits prompt generation and
                // rewrite, never Chat/messages. Do not pin this lease to just one.
                textCapability = session.textCapability
            } else if kind == .image, WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: identity) {
                try await session.validateModel(lease.reference.directory)
                reference = lease.reference; backendID = session.backendID
                operationID = "d.image.generate"; imageRecipe = .klein(capability: session.imageCapability)
            } else if kind == .music, let validate = session.validateMusicModel, let backend = session.musicBackendID,
                      entry.workflowProfileID == "d.music.generate" {
                reference = try await validate(lease.reference.directory); backendID = backend; operationID = "d.music.generate"
            } else if kind == .video, let adapter = session.videoAdapters.first(where: { "video:" + $0.modelIdentity == identity }) {
                reference = try await adapter.validateModel(lease.reference.directory); backendID = adapter.backendID
                let recipe = WorkflowVideoRecipe(profile: adapter.profile)
                videoRecipe = recipe; operationID = recipe.operationID
            } else if kind == .video, entry.workflowProfileID == "d.video.generate",
                      let validate = session.validateVideoModel, let backend = session.videoBackendID {
                reference = try await validate(lease.reference.directory); backendID = backend; operationID = "d.video.generate"
            } else { throw DIssue(code: "state.failure.modelExecutionEngineNotPrepared") }
            guard reference.directory.isFileURL,
                  reference.directory.standardizedFileURL.path == lease.reference.directory.standardizedFileURL.path,
                  reference.installationID == nil || reference.installationID == lease.modelID.rawValue,
                  reference.revision == revision else { throw DIssue(code: "state.failure.executionEngineInstallationVersionMismatch") }
            // Keep the user's selection separate from a derived execution copy.
            let pinned = ModelReference(directory: lease.reference.directory, revision: reference.revision,
                                        installationID: lease.modelID.rawValue)
            return .init(identity: identity, reference: pinned, backendID: backendID, installationID: id, operationID: operationID,
                textCapability: textCapability, imageRecipe: imageRecipe, videoRecipe: videoRecipe,
                validateLegacyReference: { missingLocation in
                    try await library.checkLegacyInstallation(id, reference: .init(directory: pinned.directory, revision: pinned.revision),
                                                              missingLocation: missingLocation)
                },
                release: { await library.release(lease) })
        } catch { await library.release(lease); throw error }
    }
    /// Shared model-manager selection for Quick and Canvas. Does not overwrite
    /// the legacy image editor's active settings with a non-image installation.
    @ObservationIgnored var workflowInstallationSelection = UUID()
    /// Registration has explicit identity and does not depend on a selected graph node.
    public func registerExplicitModel(at url: URL, kind: WorkflowModelKind, preserveExistingBinding: Bool = false) async throws -> WorkflowModelChoice {
        try await registerExplicitModel(at: url, kind: kind, preserveExistingBinding: preserveExistingBinding, beforeReplacing: nil)
    }

    func registerExplicitModel(at url: URL, kind: WorkflowModelKind, preserveExistingBinding: Bool,
                                      beforeReplacing: ((String) throws -> Void)?) async throws -> WorkflowModelChoice {
        func checkBinding(_ identity: String) throws {
            try Task.checkCancellation()
            guard WorkbenchModelAvailability.offers(configurationIdentity: identity) else {
                throw DIssue("This model is unavailable.", code: "model.availability.notInThisVersion")
            }
            guard preserveExistingBinding || beforeReplacing != nil else { return }
            let bookmarks = WorkflowModelBookmarks(settings: settings)
            let installation = try bookmarks.installation(for: identity)
            let entries = try bookmarks.entries(), inventory = try modelInventoryConfigurations()
            guard installation == nil, !entries.contains(where: { $0.identity == identity }),
                  !inventory.contains(where: { $0.identity == identity }) else {
                // A newly discovered, independent resource may still be registered
                // after the picker loses its target. Never overwrite an existing
                // bookmark in that case, even for the same model revision.
                if !preserveExistingBinding, let beforeReplacing {
                    try beforeReplacing(identity)
                    return
                }
                throw DIssue("This exact configuration already has a binding. The existing selection is preserved. Use the fixed catalog to register another resource copy, then select it explicitly.", code: "state.failure.exactConfigurationAlreadyBound")
            }
        }
        guard let session, let owner = store, !isChangingProject, !closePending else { throw DIssue(code: "state.failure.workspaceNotReadyBrief") }
        let candidates = session.modelAdapters.filter {
            $0.kind == kind && WorkbenchModelAvailability.offers(configurationIdentity: $0.identity)
        }
        if !candidates.isEmpty {
            let lease = try await access.acquire(selected: url)
            do {
                var matches: [(WorkflowModelAdapter, ModelReference)] = []
                for adapter in candidates {
                    try Task.checkCancellation()
                    do {
                        let reference = try await adapter.validateModel(lease.url)
                        guard reference.revision == adapter.modelRevision else { throw DIssue(code: "state.failure.modelValidationIdentityMismatch") }
                        matches.append((adapter, reference))
                    } catch is CancellationError { throw CancellationError() }
                    catch { /* A non-matching fixed manifest is not an execution fallback. */ }
                }
                guard matches.count <= 1 else { throw DIssue(code: "state.failure.modelDirectoryIdentityAmbiguous") }
                if let (adapter, _) = matches.first {
                    guard store === owner, !closePending else { throw DIssue(code: "state.failure.workspaceChanged") }
                    try checkBinding(adapter.identity)
                    try WorkflowModelBookmarks(settings: settings).remember(identity: adapter.identity, kind: kind,
                        name: adapter.title, bookmark: lease.bookmark)
                    await access.release(lease)
                    let choice = WorkflowModelChoice(id: adapter.identity, kind: kind, displayName: adapter.title)
                    if !explicitModelChoices.contains(where: { $0.id == choice.id }) { explicitModelChoices.append(choice) }
                    modelReadinessGeneration = UUID()
                    explicitModelReadiness[choice.id] = .available; modelIssue(nil, identity: choice.id)
                    refreshWorkflowModels()
                    return choice
                }
                await access.release(lease)
            } catch { await access.release(lease); throw error }
        }
        let identity: String
        var displayName = url.lastPathComponent
        if kind == .image, let library = modelLibrary {
            let id = try await library.registerImage(at: url)
            let lease = try await library.acquire(id)
            identity = "image:" + (lease.reference.revision ?? id.description)
            await library.release(lease)
            guard store === owner, !closePending else { throw DIssue(code: "state.failure.workspaceChanged") }
            try checkBinding(identity)
            try WorkflowModelBookmarks(settings: settings).rememberInstallation(identity: identity, id: id)
        } else {
            let lease = try await access.acquire(selected: url)
            do {
                let revision: String?
                switch kind {
                case .text:
                    guard let validate = session.validateTextModel else { throw DIssue(code: "state.failure.textImplementationNotInstalled") }
                    revision = try await validate(lease.url).revision
                case .music:
                    guard let validate = session.validateMusicModel else { throw DIssue(code: "state.failure.mrt2ImplementationNotInstalled") }
                    revision = try await validate(lease.url).revision
                case .video:
                    if FileManager.default.fileExists(atPath: lease.url.appendingPathComponent("D-VIDEO-PACK.json").path) {
                        let candidates = session.videoAdapters
                        var matches: [(WorkflowVideoAdapter, ModelReference)] = []
                        // Registration validators are read-only and do not load weights.
                        for adapter in candidates {
                            try Task.checkCancellation()
                            do { matches.append((adapter, try await adapter.validateModel(lease.url))) }
                            catch is CancellationError { throw CancellationError() }
                            catch { /* Nonmatching fixed recipe only; no execution fallback. */ }
                        }
                        guard matches.count == 1, let (adapter, value) = matches.first else {
                            throw DIssue(code: "state.failure.videoResourceImplementationAmbiguous")
                        }
                        revision = value.revision
                        displayName = WorkflowVideoRecipe(profile: adapter.profile).displayName
                    } else {
                        guard let validate = session.validateVideoModel else { throw DIssue(code: "state.failure.t2vImplementationNotInstalled") }
                        revision = try await validate(lease.url).revision
                    }
                case .pitch: throw DIssue(code: "state.failure.swiftF0DirectoryValidationFailed")
                case .image: try await session.validateModel(lease.url); revision = nil
                }
                try Task.checkCancellation()
                guard store === owner, !isChangingProject, !closePending else { throw DIssue(code: "state.failure.workspaceChanged") }
                identity = kind.rawValue + ":" + (revision ?? lease.url.lastPathComponent)
                try checkBinding(identity)
                try WorkflowModelBookmarks(settings: settings).remember(identity: identity, kind: kind,
                    name: displayName, bookmark: lease.bookmark)
                await access.release(lease)
            } catch { await access.release(lease); throw error }
        }
        let choice = WorkflowModelChoice(id: identity, kind: kind, displayName: displayName)
        if !explicitModelChoices.contains(where: { $0.id == identity }) { explicitModelChoices.append(choice) }
        modelReadinessGeneration = UUID()
        explicitModelReadiness[identity] = .available; modelIssue(nil, identity: identity)
        refreshWorkflowModels()
        return choice
    }
    public internal(set) var explicitModelChoices: [WorkflowModelChoice] = []
    public internal(set) var explicitModelReadiness: [String: SharedLibraryReadiness] = [:]
    public private(set) var explicitModelIssues: [String: String] = [:]
    public private(set) var explicitModelIssueCodes: [String: String] = [:]
    public private(set) var explicitModelIssueArguments: [String: [String: String]] = [:]
    func modelIssue(_ issue: DIssue?, identity: String) {
        explicitModelIssues[identity] = issue?.reason
        explicitModelIssueCodes[identity] = issue?.code
        explicitModelIssueArguments[identity] = issue?.arguments
    }
    public internal(set) var explicitModelChecking: Set<String> = []
    @ObservationIgnored var modelReadinessGeneration = UUID()
    @ObservationIgnored var modelReadinessRequests: [String: UUID] = [:]
    @ObservationIgnored var modelAvailabilityRevision: UInt64 = 0
    /// One memory-only observation per current explicit installation binding.
    /// Pruned with that binding set and cleared on project changes; no file I/O,
    /// progress, lease counters or last-access timestamps participate.
    struct ModelAvailabilityObservation: Equatable {
        let installation: ModelID
        let catalogID: String?, revision: String?, directory: URL?
        let storage: ModelStorageKind?, registration: ModelRegistrationState?
        let state: ModelInstallationState?, availability: ModelAvailability?
        let fileState: ModelResourceFileState?, verifiedAt: Date?, role: ModelResourceRole?
        let parent: ModelResourceID?, executionRevision: String?, recipe: String?
        let requiredPaths: [String]?
        init(installation: ModelID, record: ModelRecord?, control: ModelResourceControl?) {
            self.installation = installation
            catalogID = record?.catalogID; revision = record?.revision; directory = record?.directory
            storage = record?.storage; registration = record?.registrationState
            state = record?.state; availability = record?.availability
            fileState = control?.fileState; verifiedAt = control?.lastVerified; role = control?.role
            parent = control?.parentResourceID; executionRevision = control?.executionRevision
            recipe = control?.preparationRecipe; requiredPaths = control?.requiredPaths
        }
    }
    @ObservationIgnored var modelAvailabilityObservations: [String: ModelAvailabilityObservation] = [:]
    @ObservationIgnored var unboundModelAvailabilityObservations: [String: [ModelAvailabilityObservation]] = [:]
    /// Canvas transfers have no connected inputs. Check the injected recipe on
    /// a bound copy before leasing or validating any model directory.
    func supportsQuickSettings(_ source: WorkflowNode, entry: ModelCatalogEntry,
                                       kind: WorkflowModelKind, session: WorkbenchSession) -> Bool {
        guard let id = entry.workflowIdentity else { return false }
        var node = source
        node.parameters["modelID"] = .text(id)
        let adapter = session.modelAdapters.first { $0.identity == id && $0.kind == kind }
        if let adapter, adapter.operationID != node.operationID,
           !WorkflowModelRoutes.additionalOperations(identity: id).contains(node.operationID) { return false }
        do {
            try WorkflowRegistry.standard.validate(node)
            switch kind {
            case .image:
                if let route = DeclaredModel.route(node.operationID) {
                    return route.task == .image && route.identity == id && entry.availableDeclaration == route.model
                        && adapter?.operationID == route.id && adapter?.backendID == route.model.engine.id
                        && adapter?.modelRevision == route.model.executionRevision
                }
                let recipe: WorkflowImageRecipe
                if let adapter {
                    guard adapter.operationID == entry.workflowProfileID, let image = adapter.imageRecipe else { return false }
                    recipe = image
                } else {
                    guard WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: id) else { return false }
                    recipe = .klein(capability: session.imageCapability)
                }
                if recipe.capability != nil {
                    // The built-in value recipe also validates profile revision,
                    // dimensions, steps and guidance. No backend is invoked.
                    _ = try recipe.request(node: node, prompt: node.parameters["promptText"]?.string ?? "",
                                           seed: 0, references: [])
                } else {
                    try recipe.preflight(node: node, hasReference: false)
                }
            case .text:
                let capability = adapter == nil ? session.textCapability : adapter?.textCapability
                if let text = CompiledTextRegistration.identity(id) {
                    guard let adapter, text.matches(entry), text.accepts(adapter),
                          node.operationID == text.operation || (text.rewrite && node.operationID == "d.text.rewrite") else { return false }
                } else if let spec = TextModelProfiles.byRevision[entry.revision], spec.factory == .qwenVLM {
                    guard adapter?.operationID == spec.profile.operationID,
                          capability?.supportsOrderedMessages == true else { return false }
                } else if adapter == nil {
                    guard session.validateTextModel != nil, session.textBackendID != nil,
                          WorkflowModelRoutes.legacyTextOperations(identity: id).contains(node.operationID) else { return false }
                }
                if let capability {
                    guard (node.parameters["maximumPromptTokens"]?.integer ?? 0) <= capability.maximumPromptTokens,
                          (node.parameters["maximumOutputTokens"]?.integer ?? 0) <= capability.maximumOutputTokens else { return false }
                }
                if WorkflowModelRoutes.rejectsTextLoading(modelIdentity: id, strategy: node.parameters["loadingStrategy"]?.string ?? "automatic") { return false }
            case .video:
                if let video = session.videoAdapters.first(where: { "video:" + $0.modelIdentity == id }) {
                    guard WorkflowVideoRecipe(profile: video.profile).operationID == node.operationID else { return false }
                }
            case .music, .pitch: break
            }
            return true
        } catch { return false }
    }

    public func refreshWorkflowModels() {
        workflow?.textModelDescription = textModelStatus
        workflow?.imageModelDescription = modelStatus
        do { try rememberCurrentWorkflowModels() }
        catch {
            workflow?.reportIssue(DIssue(code: "state.context.workflowModelRecordsUnavailable", arguments: DIssue.causeArguments(for: error), diagnosticCause: error.localizedDescription))
            return
        }
        do {
            var choices: [WorkflowModelChoice] = try WorkflowModelBookmarks(settings: settings).entries().map {
                .init(id: $0.identity, kind: $0.kind, displayName: $0.name)
            }
            let catalog = try ModelCatalog.entries()
            for identity in try WorkflowModelBookmarks(settings: settings).installationIdentities() where !choices.contains(where: { $0.id == identity }) {
                guard let kind = WorkflowModelKind(rawValue: String(identity.prefix { $0 != ":" })),
                      let entry = catalog.first(where: { $0.workflowIdentity.map { $0 == identity } ?? (identity == kind.rawValue + ":" + $0.revision) }) else { continue }
                choices.append(.init(id: identity, kind: kind, displayName: entry.displayTitle))
            }
            for choice in explicitModelChoices where !choices.contains(where: { $0.id == choice.id }) { choices.append(choice) }
            if let revision = selectedModelRevision, !revision.isEmpty,
               !choices.contains(where: { $0.id == "image:" + revision }) {
                choices.append(.init(id: "image:" + revision, kind: .image, displayName: "FLUX.2 Klein · 已登记版本",
                    displayNameKey: "workflow.model.registeredKleinName"))
            }
            if let ref = session?.pitchModel {
                choices.append(.init(id: "pitch:" + (ref.revision ?? ref.directory.lastPathComponent), kind: .pitch,
                    displayName: "SwiftF0 0.1.2 · 内置", displayNameKey: "workflow.model.builtInPitchName"))
            }
            choices = choices.filter { WorkbenchModelAvailability.offers(configurationIdentity: $0.id) }.map { choice in
                let videoName = session?.videoAdapters.first { choice.id == "video:" + $0.modelIdentity }
                    .map { WorkflowVideoRecipe(profile: $0.profile).displayName }
                let name = videoName ?? ModelNodeCatalog.entries.first { choice.id == choice.kind.rawValue + ":" + $0.revision }?.title
                guard let name else { return choice }
                return .init(id: choice.id, kind: choice.kind, displayName: name)
            }
            if explicitModelChoices != choices { explicitModelChoices = choices }
            if workflow?.modelChoices != choices { workflow?.modelChoices = choices }
        } catch { workflow?.reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }

    private func restoreModelSelection(using runtime: WorkbenchSession) async {
        if let modelLibrary {
            do {
                if let value = settings.string(forKey: Self.selectedModelKey), let rawID = UUID(uuidString: value) {
                    try await applyModelSelection(ModelID(rawValue: rawID), library: modelLibrary)
                } else if let bookmark = settings.data(forKey: Self.modelBookmarkKey) {
                    modelStatus = "正在将已有模型登记到模型库，并校验完整权重。"; modelStatusCode = "state.status.addingAndChecking"
                    let previous = try await access.restore(bookmark)
                    do {
                        let id = try await modelLibrary.registerLegacyBookmark(at: previous.url)
                        await access.release(previous)
                        try await applyModelSelection(id, library: modelLibrary)
                        settings.removeObject(forKey: Self.modelBookmarkKey)
                    } catch { await access.release(previous); throw error }
                }
            } catch {
                modelStatus = "模型不可用，请在模型库中重新授权或选择模型。已有作品仍可查看和导出。"; modelStatusCode = "state.status.modelLibraryRecovery"
            }
            return
        }
        // Legacy hosts without a ModelLibrary still supply an explicit backend validator.
        // The production application injects ModelLibrary and never takes this branch.
        if let bookmark = settings.data(forKey: Self.modelBookmarkKey) {
            do {
                let model = try await access.restore(bookmark)
                do {
                    try await runtime.validateModel(model.url)
                    modelLease = model
                    modelName = model.url.lastPathComponent
                    settings.set(model.bookmark, forKey: Self.modelBookmarkKey)
                    modelStatus = "本地模型已登记；生成前会检查全部权重。"; modelStatusCode = "state.status.localModelAdded"
                } catch { await access.release(model); throw error }
            } catch {
                modelStatus = "模型不可用，请重新选择模型文件夹。已有作品仍可查看和导出。"; modelStatusCode = "state.status.modelFolderRecovery"
            }
        }
    }

    public func selectModel(id: ModelID) async {
        guard let modelLibrary, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do { try await applyModelSelection(id, library: modelLibrary) }
        catch { report(error, context: "无法使用所选模型，请检查安装状态和磁盘访问权", contextCode: "state.context.selectedModelUnavailable") }
    }

    private func applyModelSelection(_ id: ModelID, library: ModelLibrary) async throws {
        let reference = try await library.resolve(id)
        let profile = try await library.profile(for: id)
        let snapshot = await library.snapshot()
        await access.release(modelLease)
        modelLease = nil
        selectedModelID = id
        selectedModelRevision = reference.revision
        selectedModelReady = true
        imageProfile = profile
        modelName = snapshot.records.first(where: { $0.id == id }).map {
            Self.modelTitle(for: $0, in: snapshot)
        } ?? reference.directory.lastPathComponent
        modelStatus = "模型库已校验此模型；生成前会检查全部权重。"; modelStatusCode = "state.status.libraryModelChecked"
        settings.set(id.rawValue.uuidString, forKey: Self.selectedModelKey)
        startModelReadinessObservation(id: id, library: library)
    }

    private static func modelTitle(for record: ModelRecord, in snapshot: ModelLibrarySnapshot) -> String {
        snapshot.catalog.first(where: { $0.id == record.catalogID })?.title ?? record.catalogID
    }

    private func startModelReadinessObservation(id: ModelID, library: ModelLibrary) {
        modelObservation?.cancel()
        modelObservation = Task { [weak self] in
            for await snapshot in await library.changes() {
                guard let self, !Task.isCancelled, self.selectedModelID == id else { return }
                if let record = snapshot.records.first(where: { $0.id == id }) {
                    self.selectedModelReady = record.state == .installed && record.availability == .available
                    self.modelName = Self.modelTitle(for: record, in: snapshot)
                    if self.selectedModelReady {
                        self.modelStatus = "模型库已校验此模型；生成前会检查全部权重。"; self.modelStatusCode = "state.status.libraryModelChecked"
                    } else if record.availability == .needsAuthorization {
                        self.modelStatus = "所选模型需要重新授权，请在模型库中重新选择它的位置。"; self.modelStatusCode = "state.status.modelReauthorize"
                    } else if record.availability == .unavailable {
                        self.modelStatus = "所选模型所在磁盘不可用。请连接磁盘；已有作品仍可查看和导出。"; self.modelStatusCode = "state.status.modelDiskUnavailable"
                    } else {
                        self.modelStatus = "所选模型尚未安装并校验完成，请在模型库中检查进度。"; self.modelStatusCode = "state.status.modelInstallIncomplete"
                    }
                } else {
                    self.selectedModelReady = false
                    self.modelStatus = "所选模型已从模型库移除，请重新选择可用模型。"; self.modelStatusCode = "state.status.modelRemoved"
                }
            }
        }
    }

    public func registerModel(at url: URL) async {
        guard !isBusy, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            if let modelLibrary {
                let id = try await modelLibrary.registerImage(at: url)
                try await applyModelSelection(id, library: modelLibrary)
                return
            }
            guard let session else { return }
            let candidate = try await access.acquire(selected: url)
            do { try await session.validateModel(candidate.url) }
            catch { await access.release(candidate); throw error }
            await access.release(modelLease)
            modelLease = candidate
            selectedModelID = nil
            selectedModelRevision = nil
            selectedModelReady = false
            imageProfile = .flux2Klein
            modelName = candidate.url.lastPathComponent
            modelStatus = "本地模型已登记；生成前会检查全部权重。"; modelStatusCode = "state.status.localModelAdded"
            settings.set(candidate.bookmark, forKey: Self.modelBookmarkKey)
        } catch { report(error, context: "无法登记此模型；请选择完整的 FLUX.2 Klein 4B q8 文件夹", contextCode: "state.context.modelRegistrationFailed") }
    }

    /// Capture all editable values before the first suspension, then persist before admission.
    public func generate() async {
        guard canGenerate, let store, let session, let documentID = activeDocumentID else { return }
        let seed: UInt64
        if randomSeed { seed = UInt64.random(in: .min ... .max) }
        else if let parsed = UInt64(seedText.trimmingCharacters(in: .whitespacesAndNewlines)) { seed = parsed }
        else { reportIssue(DIssue(code: "state.notice.seedOutOfRange")); return }
        let id = UUID()
        let input: ImageRequest
        do { input = try imageSettings.request(prompt: prompt, seed: seed, capability: imageCapability) }
        catch { report(error, context: "生成配置暂不可执行；输入已保留", contextCode: "state.context.generationConfigurationUnavailable"); return }
        let referenceID = referenceImageAssetID
        let savedDraft = imageDraft.enqueue(draft, documentID: documentID, store: store)
        imageDraft.cancelDelay()
        let selectedID = selectedModelID
        let imageProfile = imageCapability
        let legacyReference = modelLease.map { ModelReference(directory: $0.url) }
        activeJobIDs.insert(id)
        liveStates[id] = .queued
        phases[id] = "正在保存任务"; phaseCodes[id] = "savingTask"
        startPolling()
        let preceding = admissionTail
        let admission = Task { [self] in
            defer { imageAdmissions.removeValue(forKey: id) }
            if let preceding { await preceding.value }
            do {
                try Task.checkCancellation()
                let reference: ModelReference
                if let selectedID, let modelLibrary {
                    let lease = try await modelLibrary.acquire(selectedID)
                    usageLeases[id] = lease
                    reference = lease.reference
                } else if let legacyReference {
                    reference = legacyReference
                } else {
                    throw ModelLibraryError.unavailable("尚未选择可用模型。", presentationCode: "model.failure.usableModelNotSelected")
                }
                let frozenInput: ImageRequest
                if let referenceID {
                    _ = try await savedDraft.value
                    try Task.checkCancellation()
                    let pixels = try await store.prepareImageReference(assetID: referenceID, runID: id)
                    try Task.checkCancellation()
                    frozenInput = ImageRequest(prompt: input.prompt, width: input.width, height: input.height,
                        steps: input.steps, guidanceScale: input.guidanceScale, seed: input.seed,
                        executionProfile: ImageExecutionCapability.referenceKlein4B.profile, referenceImage: pixels,
                        loadingStrategy: input.loadingStrategy)
                } else { frozenInput = input }
                let submission: InferenceInput
                if let usage = usageLeases[id], let modelLibrary {
                    let row = try await modelLibrary.catalogEntry(for: usage.modelID)
                    submission = try usage.installedImage(frozenInput, capability: imageProfile, spec: row.availableDeclaration,
                        directory: (session.artifactStore ?? store).artifactDirectory)
                } else {
                    // A directory-only legacy grant has no installation to impersonate.
                    submission = try LegacyImageFolder.input(frozenInput)
                }
                try Task.checkCancellation()
                await admit(id: id, model: reference, input: submission,
                            loadingSelection: frozenInput.loadingStrategy == .ssdLayered ? nil : .automatic,
                            documentID: documentID, savedDraft: savedDraft, store: store, session: session,
                            imageReferenceAssetID: referenceID)
            } catch {
                let cancelled = error is CancellationError && cancellationRequests.contains(id)
                await removeActive(id)
                phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id)
                liveStates.removeValue(forKey: id)
                if !cancelled { report(error, context: "任务准备失败；草稿和参考原件已保留", contextCode: "state.context.jobPreparationFailed") }
            }
        }
        admissionTail = admission
        imageAdmissions[id] = admission
        await admission.value
    }

    public func forkDocument(from assetID: UUID, acknowledgeCurrentModel: Bool = false, name: String = "从作品继续") async {
        guard navigationReady() else { return }
        guard let store, !isChangingProject, !closePending,
              let asset = manifest?.assets.first(where: { $0.id == assetID }),
              let job = manifest?.jobs.first(where: { $0.id == asset.jobID }),
              case .image(let image)? = try? job.request.documentInput() else { return }
        guard image.steps == imageCapability.steps, image.guidanceScale == imageCapability.guidanceScale else {
            reportIssue(DIssue(code: "state.notice.recipeStepsMismatch", arguments: ["steps": String(image.steps), "guidance": String(image.guidanceScale), "currentSteps": String(imageCapability.steps), "currentGuidance": String(imageCapability.guidanceScale)]))
            return
        }
        if let warning = forkCompatibilityIssue(for: assetID), !acknowledgeCurrentModel {
            reportIssue(warning)
            return
        }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            let value = ProjectDraft(prompt: image.prompt, randomSeed: false, seedText: String(image.seed),
                imageSettings: .init(width: image.width, height: image.height,
                    executionProfile: image.referenceImage == nil
                        ? (image.executionProfile ?? .init(identifier: "verified512")) : ImageExecutionCapability.scalableKlein4B.profile),
                referenceImageAssetID: job.imageReferenceAssetID)
            applyManifest(try await store.createDocument(name: name, draft: value, sourceAssetID: assetID))
            showingAllArtworks = false
            loadActiveDocument()
        } catch { audio?.resumeAdmissions(); report(error, context: "无法从作品新建创作；当前输入已保留", contextCode: "state.context.resultCreationFailed") }
    }

    /// Accept only the current instance and a nonstale revision after actor suspension.
    static func acceptsManifest(_ updated: ProjectManifest, current: ProjectManifest?) -> Bool {
        guard let current else { return false }
        return current.id == updated.id &&
            current.effectiveInstanceID == updated.effectiveInstanceID &&
            updated.revision >= current.revision
    }

    func applyManifest(_ updated: ProjectManifest) {
        // Actor calls can resume out of order on the main executor. A stale snapshot must not
        // hide a later saved artwork or queued request.
        guard Self.acceptsManifest(updated, current: manifest) else { return }
        manifest = updated
        audio?.synchronize(updated)
    }

    func closeDrainedProject(discardEdits: Bool = false) async -> Bool {
        stopVideoPreview()
        if text?.hasPendingCandidate == true {
            reportIssue(DIssue(code: "state.notice.textDecisionBeforeCloseBrief"))
            return false
        }
        guard let store else {
            modelObservation?.cancel()
            modelObservation = nil
            return true
        }
        do {
            // A read can finish after close, but an admitted metadata write
            // must finish before its Store and lease are released.
            _ = await workflowOpenTask?.collectionWrite?.value
            try await workflow?.prepareForClose(discardEdits: discardEdits)
            try await projectQuick?.prepareForTermination(discardEdits: discardEdits)
            try await chat?.prepareForTermination(discardEdits: discardEdits)
            if discardEdits {
                // Admitted asset/selection writes belong to their owners, even on discard.
                await selectionWriteTail?.value
                await metadataWriteTail?.value
            } else {
                try await flushDraft(to: store)
            }
            for (id, outcome) in pendingSaves {
                try await persist(id: id, outcome: outcome, store: store)
                pendingSaves.removeValue(forKey: id)
            }
            if let session {
                try await session.cleanup()
            }
            for document in (await store.snapshot()).documents where document.audioDraft != nil {
                _ = try await store.invalidatePitchCandidates(documentID: document.id)
            }
            // There are no unsaved drafts or terminal outcomes now. If another editor changed
            // the manifest, closing preserves their bytes; the next open validates that file.
            try await store.close(preserveExternalChanges: true)
            // Admission stays closed during this entire operation. Preserve a usable runtime
            // if a preceding disk/cleanup operation fails and the user needs to retry.
            if let session { await session.shutdown() }
            audio?.deactivateAfterClose()
            recordings.detachAfterDrain()
            workflowPreviewReference = nil; workflowPreviewRequestID = nil
            stopVideoPreview()
            await access.release(videoModelLease)
            videoModelLease = nil; videoReference = nil
            videoModelStatus = "选择已准备的 Wan2.1 T2V-1.3B 模型"; videoModelStatusCode = "state.status.chooseWan"
            audioCreationTransport.shutdown()
            await access.release(audioModelLease)
            audioModelLease = nil
            audioReference = nil
            await access.release(musicModelLease)
            musicModelLease = nil
            musicReference = nil
            musicModelStatusCode = "state.status.chooseMRT"
            playbackDocumentID = nil
            stableAudioModelStatus = "选择已安装的本地声音模型"; stableAudioModelStatusCode = "state.status.chooseAudio"
            audio = nil
            self.store = nil
            projectQuick = nil
            chat = nil
            modelReadinessGeneration = UUID()
            explicitModelChoices = []
            workflowInstallations = [:]; preferredInstallations = [:]
            explicitModelReadiness = [:]
            explicitModelIssues = [:]; explicitModelIssueCodes = [:]; explicitModelIssueArguments = [:]
            explicitModelChecking = []
            modelAvailabilityObservations = [:]
            unboundModelAvailabilityObservations = [:]
            workflow?.deactivateAfterClose()
            workflow = nil
            workflowOpenTask?.task.cancel()
            workflowOpenTask = nil
            advanceWorkflowOpening()
            isOpeningWorkflow = false
            session = nil
            await access.release(textModelLease)
            textModelLease = nil
            textReference = nil
            textBinding.detach()
            imageDraft.detachAfterDrain()
            textModelState = .choose
            await access.release(modelLease)
            destinationIntent = UUID()
            invalidExportReason = nil
            exportLocation = .unset
            activeIsTemporary = false; activeInvalidReason = nil
            await access.release(workflowDestinationLease)
            workflowDestinationLease = nil
            await access.release(projectLease)
            projectLease = nil
            modelLease = nil
            modelName = nil
            selectedModelID = nil
            selectedModelRevision = nil
            selectedModelReady = false
            modelObservation?.cancel()
            modelObservation = nil
            imageProfile = .flux2Klein
            modelStatus = modelLibrary == nil ? "请选择已安装的 FLUX.2 Klein 4B q8 模型文件夹。" : "请在模型库中安装或选择可用模型。"
            modelStatusCode = modelLibrary == nil ? "state.status.chooseKlein" : "state.status.chooseLibrary"
            manifest = nil
            lastDocuments = [:]
            navigationEpoch &+= 1
            showingAllArtworks = false
            projectURL = nil
            selectedAssetID = nil
            assetURLs = [:]
            phases = [:]; phaseCodes = [:]
            progress = [:]
            liveStates = [:]
            return true
        } catch {
            workflow?.cancelClosing()
            audio?.resumeAdmissions()
            report(error, context: "项目尚未安全保存，暂不能关闭。请恢复磁盘访问后重试", contextCode: "state.context.projectCloseSaveIncomplete")
            return false
        }
    }

}

extension ProjectSession {
    /// Read only the existing preference records and already-held references.
    /// This does not restore bookmarks, enumerate directories, validate, or register.
    public func modelInventoryConfigurations() throws -> [ModelReadOnlyConfiguration] {
        let bookmarks = WorkflowModelBookmarks(settings: settings)
        var result: [ModelReadOnlyConfiguration] = []
        for entry in try bookmarks.entries() where try bookmarks.installation(for: entry.identity) == nil {
            let fingerprint = DChecksum.sha256(entry.bookmark)
            result.append(.init(id: "bookmark:" + entry.identity + ":" + fingerprint, title: entry.name, identity: entry.identity, location: nil, selectable: true))
        }
        for (kind, reference) in [("text", textReference), ("audio", audioReference), ("music", musicReference), ("video", videoReference)] {
            if let reference {
                let identity = kind + ":" + (reference.revision ?? reference.directory.lastPathComponent)
                guard try bookmarks.installation(for: identity) == nil else { continue }
                guard !result.contains(where: { $0.identity == identity }) else { continue }
                result.append(.init(id: "reference:" + identity + ":" + reference.directory.standardizedFileURL.path, title: reference.directory.lastPathComponent, identity: identity, location: reference.directory))
            }
        }
        return result
    }
}
