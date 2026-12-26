import DInference
import CryptoKit
import Foundation
import Observation

public enum AudioCreationCandidateAction: Sendable {
    case select(UUID?), adopt(UUID?), reject(UUID, Bool)
}

public enum VideoCreationCandidateAction: Sendable {
    case select(UUID?), adopt(UUID?), reject(UUID, Bool)
}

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
    private var creationNames: ProjectCreationNames { .init(text: creationText) }
    public private(set) var manifest: ProjectManifest?
    public private(set) var projectURL: URL?
    /// Quick records restored with a named project keep that project instance as owner.
    public private(set) var projectQuick: QuickGenerationController?
    public private(set) var chat: ChatController?
    public private(set) var modelName: String?
    public private(set) var selectedModelID: ModelID?
    public private(set) var imageProfile: ImageModelProfile = .flux2Klein
    private var selectedModelReady = false
    public private(set) var modelStatus = "请选择已安装的 FLUX.2 Klein 4B q8 模型文件夹。" { didSet { modelStatusCode = nil } }
    public private(set) var modelStatusCode: String? = "state.status.chooseKlein"
    public var prompt = "" { didSet { scheduleDraftSave() } }
    public var randomSeed = true { didSet { scheduleDraftSave() } }
    public var seedText = "0" { didSet { scheduleDraftSave() } }
    public var imageSettings: ImageGenerationSettings = .legacy { didSet { scheduleDraftSave() } }
    public private(set) var referenceImageAssetID: UUID? { didSet { scheduleDraftSave() } }
    @ObservationIgnored private var imageAdmissions: [UUID: Task<Void, Never>] = [:]
    public var referenceImageAsset: ProjectAsset? {
        manifest?.assets.first { $0.id == referenceImageAssetID }
    }
    public var imageCapability: ImageExecutionCapability { session?.imageCapability ?? .verified512 }
    public var textCapability: TextExecutionCapability? { session?.textCapability }
    public var audioCapability: AudioExecutionCapability? { session?.audioCapability }
    public var musicCapability: AudioExecutionCapability? { session?.musicCapability }
    private var parameterEditingErrors: [CreatorMode: String] = [:]

    /// Transient field parsing errors block all submission paths, including shortcuts.
    /// They are not project content and must not leak across document navigation.
    public func setParameterEditingError(_ error: String?, for mode: CreatorMode, documentID: UUID?) {
        guard let documentID, activeDocumentID == documentID else { return }
        parameterEditingErrors[mode] = error
    }

    public var imageConfigurationError: String? {
        if let error = parameterEditingErrors[.image] { return error }
        if referenceImageAssetID != nil && !imageCapability.supportsReferenceImage {
            return "当前图像后端不支持参考编辑；请切换已支持该能力的模型部署。"
        }
        do { _ = try imageSettings.request(prompt: "validation", seed: 0, capability: imageCapability); return nil }
        catch { return error.localizedDescription }
    }
    public var textConfigurationError: String? {
        parameterEditingErrors[.text] ?? textConfigurationIssue?.reason
    }
    public var textConfigurationIssue: WorkflowIssue? {
        guard let text, let capability = textCapability else { return nil }
        let settings = text.editor.document.generationSettings
        do {
            try capability.validate(TextRequest(prompt: "validation", maxTokens: settings.maximumOutputTokens,
                execution: .init(profile: settings.profile, maximumPromptTokens: settings.maximumPromptTokens)))
            return nil
        } catch { return WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed", arguments: WorkflowIssue.causeArguments(for: error)) }
    }

    public func updateTextGenerationSettings(_ value: TextGenerationSettings, documentID: UUID) {
        guard activeDocumentID == documentID, let text, text.editor.document.id == documentID,
              !isChangingProject, !closePending, textSources?.isSaving != true else { return }
        text.updateGenerationSettings(value)
        textSources?.synchronizeTarget(text.editor.document)
    }
    public private(set) var selectedAssetID: UUID?
    public private(set) var showingAllArtworks = false
    /// Hosts can keep inspection/comparison stable while new results are published.
    public var automaticResultSelectionEnabled = true {
        didSet { selectionVersion &+= 1 }
    }
    public var documents: [ProjectDocument] { manifest?.documents ?? [] }
    public var activeDocumentID: UUID? { manifest?.activeDocumentID }
    public var activeDocument: ProjectDocument? { manifest?.activeDocument }
    public var documentJobs: [ProjectJob] {
        manifest?.jobs.filter { $0.documentID == activeDocumentID } ?? []
    }
    public var visibleAssets: [ProjectAsset] {
        guard let manifest else { return [] }
        guard activeDocument?.kind == .image || showingAllArtworks else { return [] }
        if showingAllArtworks { return manifest.assets.filter { $0.mediaType == "image/png" } }
        let jobs = Set(documentJobs.map(\.id))
        return manifest.assets.filter {
            $0.mediaType == "image/png"
                && ($0.id == activeDocument?.sourceAssetID || $0.id == referenceImageAssetID || $0.jobID.map(jobs.contains) == true)
        }
    }
    public var errorMessage: String? { didSet { errorCode = nil; errorArguments = [:] } }
    public private(set) var errorCode: String?
    public private(set) var errorArguments: [String: String] = [:]
    public func reportIssue(_ issue: WorkflowIssue) {
        errorMessage = issue.reason; errorCode = issue.code; errorArguments = issue.arguments ?? [:]
    }
    public private(set) var isChangingProject = false
    public private(set) var phases: [UUID: String] = [:]
    public private(set) var phaseCodes: [UUID: String] = [:]
    public private(set) var progress: [UUID: Double] = [:]
    public private(set) var liveStates: [UUID: JobState] = [:]
    public private(set) var assetURLs: [UUID: URL] = [:]
    public private(set) var activeJobIDs: Set<UUID> = []
    public private(set) var workflow: WorkflowController?
    public private(set) var workflowOpeningID = UUID()
    #if DEBUG
    @ObservationIgnored public private(set) var finderFrameRequest: UUID?
    public func recordFinderCanvasDraw(request: UUID, opening: UUID) {
        guard finderFrameRequest == request, workflowOpeningID == opening else { return }
        finderFrameRequest = nil
        FinderOpenTiming.record("canvas-first-draw", request: request)
    }
    #endif
    public private(set) var isOpeningWorkflow = false
    public private(set) var workflowOpenIssue: WorkflowIssue?
    public private(set) var text: ProjectTextController?
    public private(set) var textSources: ProjectTextSourcesController?
    public let textSourcesEnabled: Bool
    public private(set) var pitchResult: PitchAnalysisResult?
    public private(set) var pitchResultAssetID: UUID?
    public private(set) var pitchStatus: String? { didSet { pitchStatusCode = nil; pitchStatusArguments = [:] } }
    public private(set) var pitchStatusCode: String?
    public private(set) var pitchStatusArguments: [String: String] = [:]
    @ObservationIgnored private var pitchAdmissions: [UUID: Task<Void, Never>] = [:]
    public var hasPitchEngine: Bool { session?.pitchBackendID != nil }
    public var pitchModelIdentity: String {
        if explicitModelChoices.contains(where: { $0.kind == .pitch && $0.id == ModelCatalog.pitchIdentity }) {
            return ModelCatalog.pitchIdentity
        }
        return session?.pitchModel.map { "pitch:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
    }
    @ObservationIgnored private var pitchRunBindings: [UUID: WorkflowModelBinding] = [:]
    public var pitchIsBusy: Bool {
        !pitchAdmissions.isEmpty || documentJobs.contains { job in
            if case .pitch = job.request.input { return activeJobIDs.contains(job.id) || pendingSaves[job.id] != nil }
            return false
        }
    }
    public var pitchIsStale: Bool {
        guard let result = pitchResult, let draft = audio?.document ?? activeDocument?.audioDraft else { return pitchResult != nil }
        if audio?.isDirty == true { return true }
        return (pitchResultAssetID.map { activeDocument?.pitchAnalysis?.expiredAssetIDs.contains($0) == true } ?? false)
            || result.source.documentID != draft.id || result.source.assetID != draft.assetID
            || result.source.documentRevision != draft.revision
    }
    public var pitchHasSaved: Bool {
        guard let id = pitchResultAssetID else { return false }
        return activeDocument?.pitchAnalysis?.acceptedAssetIDs.contains(id) == true
    }
    public var canAnalyzePitch: Bool {
        hasPitchEngine && !pitchModelIdentity.isEmpty && activeDocument?.audioDraft != nil && audio?.canEdit == true
            && audio?.hasUnsubmittedInput == false && !isChangingProject && !closePending
            && !isBusy && (activeDocument?.pitchAnalysis?.selectedAssetID == nil || pitchHasSaved)
    }

    public func analyzePitch() async {
        guard canAnalyzePitch, let documentID = activeDocumentID, let store, let session,
              let backendID = session.pitchBackendID,
              let audio else { return }
        let contextID = audio.contextID
        let identity = pitchModelIdentity
        let id = UUID(); let preceding = admissionTail
        activeJobIDs.insert(id); liveStates[id] = .preparing; phases[id] = "正在准备原声音高分析"; phaseCodes[id] = "preparingPitch"
        pitchStatus = nil
        audio.transport.stopPlayback(); stopVideoPreview(); startPolling()
        let admission = Task { [self] in
            defer { pitchAdmissions.removeValue(forKey: id) }
            if let preceding { await preceding.value }
            do {
                guard await audio.flushPendingWrites() else { throw AudioMediaError.unavailable("请先保存原声输入", presentationCode: "media.audio.unavailable.saveSourceAudioFirst") }
                try Task.checkCancellation()
                guard self.audio?.contextID == contextID, activeDocumentID == documentID else { throw CancellationError() }
                let binding = try await resolveWorkflowModel(.pitch, identity: identity, session: session)
                pitchRunBindings[id] = binding
                try Task.checkCancellation()
                guard self.audio?.contextID == contextID, activeDocumentID == documentID else { throw CancellationError() }
                let reference = binding.reference
                let input = try await store.preparePitchInput(documentID: documentID, runID: id)
                try Task.checkCancellation()
                guard self.audio?.contextID == contextID, activeDocumentID == documentID else { throw CancellationError() }
                let saved = Task<ProjectManifest, Error> { await store.snapshot() }
                let request = InferenceRequest(id: id, model: reference, input: .pitch(input))
                await admit(request, documentID: documentID, savedDraft: saved, store: store,
                            session: session, backendID: backendID)
            } catch {
                let cancelled = error is CancellationError
                await removeActive(id); phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id); liveStates.removeValue(forKey: id)
                pitchStatus = cancelled ? "识别已取消，原声保持不变。" : "识别未开始：" + error.localizedDescription
                pitchStatusCode = cancelled ? "state.pitch.cancelled" : "state.pitch.notStarted"; pitchStatusArguments = cancelled ? [:] : WorkflowIssue.causeArguments(for: error)
                if !cancelled { report(error, context: "音高分析未提交，原声保持不变", contextCode: "state.context.pitchNotSubmitted") }
            }
        }
        pitchAdmissions[id] = admission; admissionTail = admission
        await admission.value
    }

    public func cancelPitchAnalysis() async {
        let ids = Set(pitchAdmissions.keys).union(documentJobs.compactMap { job in
            if case .pitch = job.request.input, activeJobIDs.contains(job.id) { return job.id }
            return nil
        })
        for id in ids { await cancel(id) }
    }

    public func refreshPitchAnalysis() async {
        let documentID = activeDocumentID
        guard let store, let id = activeDocument?.pitchAnalysis?.selectedAssetID else {
            pitchResult = nil; pitchResultAssetID = nil; return
        }
        do {
            let result = try await store.readPitchAnalysis(assetID: id)
            guard documentID == activeDocumentID, activeDocument?.pitchAnalysis?.selectedAssetID == id else { return }
            pitchResult = result; pitchResultAssetID = id
        } catch {
            guard documentID == activeDocumentID else { return }
            pitchResult = nil; pitchResultAssetID = id
            pitchStatus = "已保存分析暂不可读取：" + error.localizedDescription
            pitchStatusCode = "state.pitch.savedUnavailable"; pitchStatusArguments = WorkflowIssue.causeArguments(for: error)
        }
    }

    public func decidePitchAnalysis(accept: Bool) async {
        guard !isChangingProject, !pitchIsBusy, let store, let id = pitchResultAssetID,
              let documentID = activeDocumentID, !accept || !pitchIsStale else { return }
        do {
            let saved = try await store.decidePitchAnalysis(assetID: id, documentID: documentID, accept: accept)
            guard self.store === store, documentID == activeDocumentID else { return }
            applyManifest(saved)
            pitchStatus = accept ? "分析已保留，原始录音未改变。" : "候选已拒绝，原声与已保留分析未改变。"
            pitchStatusCode = accept ? "state.pitch.retained" : "state.pitch.rejected"
            await refreshPitchAnalysis()
        } catch {
            guard self.store === store, documentID == activeDocumentID else { return }
            pitchStatus = error.localizedDescription; pitchStatusCode = WorkflowIssue.presentation(for: error)?.code ?? "workflow.stepStatus.failed"; pitchStatusArguments = WorkflowIssue.presentation(for: error)?.arguments ?? [:]; report(error, context: "候选决定未保存，可重试", contextCode: "state.context.candidateDecisionNotSaved")
        }
    }

    public func exportPitchAnalysis(to url: URL) async {
        guard !isChangingProject, !pitchIsBusy, let store, let id = pitchResultAssetID else { return }
        let documentID = activeDocumentID
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try await store.exportPitchAnalysis(assetID: id, to: url)
            guard self.store === store, documentID == activeDocumentID, pitchResultAssetID == id else { return }
            pitchStatus = "分析JSON已导出。"; pitchStatusCode = "state.pitch.exported"
        } catch {
            guard self.store === store, documentID == activeDocumentID else { return }
            pitchStatus = error.localizedDescription; pitchStatusCode = WorkflowIssue.presentation(for: error)?.code ?? "workflow.stepStatus.failed"; pitchStatusArguments = WorkflowIssue.presentation(for: error)?.arguments ?? [:]; report(error, context: "分析未导出；已有文件保持不变", contextCode: "state.context.analysisNotExported")
        }
    }

    public private(set) var audio: ProjectAudioController?
    public private(set) var videoCreationContextID = UUID()
    public private(set) var videoCreationDraft: VideoCreationDraft?
    public private(set) var videoModelStatus = "选择已准备的 Wan2.1 T2V-1.3B 模型" { didSet { videoModelStatusCode = nil } }
    public private(set) var videoModelStatusCode: String? = "state.status.chooseWan"
    public private(set) var isRegisteringVideoModel = false
    public private(set) var videoPreviewURL: URL?
    public private(set) var videoPreviewIdentity = UUID()
    public var videoCapability: VideoExecutionCapability { session?.videoCapability ?? .wan21 }
    public var defaultMemoryBudgetBytes: UInt64 { session?.defaultMemoryBudgetBytes ?? 12 * 1024 * 1024 * 1024 }
    @ObservationIgnored private var videoCreationDocumentID: UUID?
    @ObservationIgnored private var videoCreationPersistedRevision: UUID?
    @ObservationIgnored private var videoCreationWriteTail: Task<Void, Never>?
    @ObservationIgnored private var videoAdmissions: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var videoAdmissionDocuments: [UUID: UUID] = [:]
    @ObservationIgnored private var videoModelLease: LocationAccess.Lease?
    @ObservationIgnored private var videoReference: ModelReference?
    @ObservationIgnored private var videoPreviewInspection: Task<URL, Error>?
    @ObservationIgnored private var videoPreviewDrain: Task<Void, Never>?
    public private(set) var audioCreationContextID = UUID()
    public private(set) var audioCreationDraft: AudioCreationDraft?
    private var musicModelStatus = "选择已安装的 Magenta RealTime 2 small 模型" { didSet { musicModelStatusCode = nil } }
    public private(set) var musicModelStatusCode: String? = "state.status.chooseMRT"
    private var selectedAudioReference: ModelReference? {
        audioCreationDraft?.profile == .conditionedMusic ? musicReference : audioReference
    }
    private var selectedAudioBackendID: String? {
        audioCreationDraft?.profile == .conditionedMusic ? session?.musicBackendID : session?.audioBackendID
    }
    private var stableAudioModelStatus = "选择已安装的本地声音模型" { didSet { stableAudioModelStatusCode = nil } }
    public private(set) var stableAudioModelStatusCode: String? = "state.status.chooseAudio"
    public private(set) var isRegisteringAudioModel = false
    public let audioCreationTransport: AudioTransport
    public private(set) var workflowRecordingNodeID: UUID?
    public private(set) var chatRecordingSessionID: UUID?
    @ObservationIgnored private var chatCapture: (id: UUID, chat: ChatController, store: ProjectStore, audio: ProjectAudioController, identity: AudioCaptureHandle?, locale: String, transcriptName: String, draftName: String)?
    @ObservationIgnored private var workflowCapture: (id: UUID, controller: WorkflowController, target: WorkflowAssetBindingTarget, audio: ProjectAudioController, admitted: Bool, identity: AudioCaptureHandle?)?
    public private(set) var workflowPreviewReference: WorkflowAssetReference?
    @ObservationIgnored private var workflowPreviewRequestID: UUID?
    @ObservationIgnored private var audioCreationDocumentID: UUID?
    @ObservationIgnored private var audioCreationPersistedRevision: UUID?
    @ObservationIgnored private var audioCreationWriteTail: Task<Void, Never>?
    @ObservationIgnored private var audioAdmissions: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var audioAdmissionDocuments: [UUID: UUID] = [:]
    @ObservationIgnored private var audioModelLease: LocationAccess.Lease?
    @ObservationIgnored private var audioReference: ModelReference?
    @ObservationIgnored private var musicModelLease: LocationAccess.Lease?
    @ObservationIgnored private var musicReference: ModelReference?
    public private(set) var textModelState: TextModelProfiles.Status = .choose
    public var textModelStatus: String { textModelState.description }
    public private(set) var isTextWorking = false
    public private(set) var isRegisteringTextModel = false
    public private(set) var creatorMode: CreatorMode = .image
    public private(set) var navigationEpoch: UInt64 = 0
    private var lastDocuments: [CreatorMode: UUID] = [:]
    public var availableCreatorModes: [CreatorMode] {
        [.image] + (session?.textBackendID == nil ? [] : [.text]) + (audioEnabled ? [.audio] : []) + [.video]
    }
    /// The retained active document remains a storage fact while an empty workspace is visible.
    public var presentedDocument: ProjectDocument? {
        activeDocument.flatMap { CreatorMode($0.kind) == creatorMode ? $0 : nil }
    }
    public struct RecentProject: Identifiable, Codable, Sendable {
        public let id: UUID
        public let name: String
        fileprivate let bookmark: Data
        public let instanceID: UUID?
        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            bookmark = try values.decode(Data.self, forKey: .bookmark)
            instanceID = try values.decodeIfPresent(UUID.self, forKey: .instanceID)
        }
        private enum CodingKeys: String, CodingKey { case id, name, bookmark, instanceID }
        fileprivate init(id: UUID, name: String, bookmark: Data, instanceID: UUID?) {
            self.id = id; self.name = name; self.bookmark = bookmark; self.instanceID = instanceID
        }
        public var effectiveInstanceID: UUID { instanceID ?? id }
    }
    public var recentProjects: [RecentProject] {
        guard let data = settings.data(forKey: "workbench.recentProjects.v1"), data.count <= 262_144,
              let entries = try? JSONDecoder().decode([RecentProject].self, from: data) else { return [] }
        return Array(entries.prefix(10))
    }
    public var hasLegacyRecentProject: Bool { settings.data(forKey: Self.projectBookmarkKey) != nil }
    private var isInternalWorkspace = false
    private func rememberProject() async {
        guard !isInternalWorkspace, !isTemporaryChatWorkspace,
              let manifest, let lease = projectLease else { return }
        var entries: [RecentProject] = []
        for entry in recentProjects where entry.effectiveInstanceID != manifest.effectiveInstanceID {
            if entry.instanceID == nil, entry.id == manifest.id,
               await access.matches(entry.bookmark, canonicalURL: lease.url) { continue }
            entries.append(entry)
        }
        guard projectLease?.id == lease.id else { return }
        entries.insert(RecentProject(id: manifest.effectiveInstanceID, name: manifest.name, bookmark: lease.bookmark,
                                     instanceID: manifest.instanceID), at: 0)
        entries = Array(entries.prefix(10))
        // Preserve the association of grant and instance even at the recents byte limit.
        while !entries.isEmpty, let data = try? JSONEncoder().encode(entries) {
            if data.count <= 262_144 {
                settings.set(data, forKey: "workbench.recentProjects.v1")
                settings.set(lease.bookmark, forKey: Self.projectBookmarkKey)
                lastProject = .init(name: manifest.name, state: .available)
                break
            }
            entries.removeLast()
        }
    }
    @discardableResult public func openRecentProject(id: UUID) async -> Bool {
        guard let entry = recentProjects.first(where: { $0.effectiveInstanceID == id }), !isChangingProject else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        guard await closeForProjectChange() else { return false }
        errorMessage = nil
        do {
            let lease = try await access.restore(entry.bookmark)
            do {
                let candidate = try await ProjectStore.open(at: lease.url, creationNames: creationNames, expectedInstanceID: entry.instanceID)
                try await activate(candidate, lease: lease)
                advanceWorkflowOpening()
                return errorMessage == nil
            } catch { await access.release(lease); throw error }
        } catch { report(error, context: "最近项目暂不可用；请连接原磁盘或使用打开项目重新定位", contextCode: "state.context.recentProjectUnavailable"); return false }
    }

    @discardableResult public func selectCreatorMode(_ mode: CreatorMode) async -> Bool {
        guard manifest != nil, availableCreatorModes.contains(mode), navigationReady(),
              let store, !isChangingProject, !closePending else { return false }
        if let current = presentedDocument { lastDocuments[creatorMode] = current.id }
        if let id = lastDocuments[mode], documents.contains(where: { $0.id == id && CreatorMode($0.kind) == mode }) {
            return await selectDocument(id: id)
        }
        if let document = documents.first(where: { CreatorMode($0.kind) == mode }) {
            return await selectDocument(id: document.id)
        }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            creatorMode = mode
            navigationEpoch &+= 1
            showingAllArtworks = false
            audio?.resumeAdmissions()
            return true
        } catch { audio?.resumeAdmissions(); report(error, context: "草稿未能安全保存，仍留在当前模态", contextCode: "state.context.draftSaveModeRetained"); return false }
    }

    public var canRewriteText: Bool {
        creatorMode == .text && text?.canRewrite == true && textReference != nil && !isBusy && !isChangingProject
            && !closePending && !showingAllArtworks && !isRegisteringTextModel && textConfigurationError == nil
    }
    @ObservationIgnored private var textReference: ModelReference?
    @ObservationIgnored private var textModelLease: LocationAccess.Lease?
    @ObservationIgnored private var textWork: Task<Void, Never>?
    @ObservationIgnored private var textContextID = UUID()
    public var isBusy: Bool { chat?.isBusy == true || chatCapture != nil || projectQuick?.isRunning == true || projectQuick?.isImporting == true || workflow?.isRunning == true || workflow?.isSaving == true || !activeJobIDs.isEmpty || isTextWorking || textSources?.isSaving == true || audio?.isBusy == true }
    public var canGenerate: Bool {
        creatorMode == .image && manifest != nil && activeDocument?.kind == .image && !isTextWorking && ((selectedModelID != nil && selectedModelReady) || modelLease != nil)
        && !isChangingProject && !showingAllArtworks && !closePending && pendingSaves.isEmpty
        && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && activeJobIDs.count < 8
        && imageConfigurationError == nil
    }
    public var selectedAsset: ProjectAsset? { manifest?.assets.first { $0.id == selectedAssetID } }
    public var selectedJob: ProjectJob? {
        guard let asset = selectedAsset else { return nil }
        return manifest?.jobs.first { $0.id == asset.jobID }
    }

    @ObservationIgnored private let factory: @Sendable (URL) async throws -> WorkbenchSession
    @ObservationIgnored private let closeDecision: @MainActor @Sendable () async -> ProjectCloseDecision
    @ObservationIgnored public let modelLibrary: ModelLibrary?
    @ObservationIgnored private let settings: UserDefaults
    @ObservationIgnored private let audioEnabled: Bool
    @ObservationIgnored private let audioRecordingEnabled: Bool
    @ObservationIgnored private let injectedAudioTransport: AudioTransport?
    @ObservationIgnored private let access = LocationAccess()
    @ObservationIgnored private var workflowDestinationLease: LocationAccess.Lease?
    @ObservationIgnored private var projectLease: LocationAccess.Lease?
    @ObservationIgnored private var modelLease: LocationAccess.Lease?
    @ObservationIgnored private var usageLeases: [UUID: ModelUsageLease] = [:]
    @ObservationIgnored private var store: ProjectStore?
    @ObservationIgnored private var session: WorkbenchSession?
    @ObservationIgnored private var workflowOpenTask: (
        id: UUID, task: Task<Void, Never>, collectionWrite: Task<ProjectManifest, Never>?
    )?
    @ObservationIgnored private var workflowCloseWaiter: CheckedContinuation<Void, Never>?
    #if DEBUG
    @ObservationIgnored var loadWorkflowController: @MainActor (WorkflowController) async throws -> Void = { controller in
        await controller.load()
    }
    #endif
    @ObservationIgnored private var handles: [UUID: InferenceRun] = [:]
    @ObservationIgnored private var workers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var cancellationRequests: Set<UUID> = []
    @ObservationIgnored private var pendingSaves: [UUID: RunOutcome] = [:]
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var modelObservation: Task<Void, Never>?
    @ObservationIgnored private var draftWriter: Task<Void, Never>?
    @ObservationIgnored private var draftSaveFailed = false
    @ObservationIgnored private var draftWriteTail: Task<Void, Never>?
    @ObservationIgnored private var selectionWriteTail: Task<Void, Never>?
    @ObservationIgnored private var metadataWriteTail: Task<Void, Never>?
    @ObservationIgnored private var applyingDraft = false
    @ObservationIgnored private var draftEditVersion: UInt64 = 0
    @ObservationIgnored private var selectionVersion: UInt64 = 0
    @ObservationIgnored private var selectedModelRevision: String?
    @ObservationIgnored private var admissionTail: Task<Void, Never>?
    @ObservationIgnored private var closePending = false {
        didSet {
            guard !closePending else { return }
            let reader = workflowCloseWaiter
            workflowCloseWaiter = nil
            reader?.resume()
        }
    }
    private static let projectBookmarkKey = "workbench.projectBookmark.v1"
    private static let modelBookmarkKey = "workbench.modelBookmark.v1"
    private static let selectedModelKey = "workbench.selectedModelID.v1"

    public init(sessionFactory: @escaping @Sendable (URL) async throws -> WorkbenchSession,
                settings: UserDefaults = .standard,
                modelLibrary: ModelLibrary? = nil,
                audioEnabled: Bool = false,
                audioRecordingEnabled: Bool = false,
                audioTransport: AudioTransport? = nil,
                audioCreationTransport: AudioTransport? = nil,
                textSourcesEnabled: Bool = false,
                closeDecision: @escaping @MainActor @Sendable () async -> ProjectCloseDecision = { .keepOpen }) {
        self.closeDecision = closeDecision
        self.factory = sessionFactory
        self.settings = settings
        self.modelLibrary = modelLibrary
        self.audioEnabled = audioEnabled
        self.audioRecordingEnabled = audioRecordingEnabled
        self.injectedAudioTransport = audioTransport
        self.audioCreationTransport = audioCreationTransport ?? AudioTransport(recordingEnabled: false)
        self.textSourcesEnabled = textSourcesEnabled
        if let bookmark = settings.data(forKey: Self.projectBookmarkKey) {
            lastProject = .init(name: recentProjects.first { $0.bookmark == bookmark }?.name, state: .unchecked)
        }
        if modelLibrary != nil { modelStatus = "请在模型库中安装或选择可用模型。"; modelStatusCode = "state.status.chooseLibrary" }
    }

    public func clearError() { errorMessage = nil }
    public func presentDocumentError(_ error: any Error) {
        errorMessage = error.localizedDescription
        errorCode = WorkflowIssue.presentation(for: error)?.code; errorArguments = WorkflowIssue.presentation(for: error)?.arguments ?? [:]
    }

    private var draft: ProjectDraft { ProjectDraft(prompt: prompt, randomSeed: randomSeed, seedText: seedText,
        imageSettings: imageSettings, referenceImageAssetID: referenceImageAssetID) }

    private func scheduleDraftSave() {
        guard !applyingDraft else { return }
        draftEditVersion &+= 1
        guard !isChangingProject, !closePending else { return }
        scheduleImageDebounce()
    }
    private func scheduleImageDebounce() {
        guard let store, let documentID = activeDocumentID, activeDocument?.kind == .image else { return }
        draftWriter?.cancel()
        let value = draft
        draftWriter = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, self.store === store, !Task.isCancelled else { return }
            let write = self.queueDraftWrite(value, documentID: documentID, store: store)
            do {
                let updated = try await write.value
                guard self.store === store else { return }
                self.applyManifest(updated)
                self.draftSaveFailed = false
            } catch {
                guard self.store === store else { return }
                if !self.draftSaveFailed { self.report(error, context: "草稿暂未保存，请恢复项目磁盘访问后重试", contextCode: "state.context.draftSaveDiskRecovery") }
                self.draftSaveFailed = true
            }
        }
    }

    /// A debounce cancellation must not cancel or overtake an already admitted disk write.
    private func queueDraftWrite(_ value: ProjectDraft, documentID: UUID,
                                 store: ProjectStore) -> Task<ProjectManifest, Error> {
        let preceding = draftWriteTail
        let write = Task {
            if let preceding { await preceding.value }
            return try await store.saveDraft(value, documentID: documentID)
        }
        draftWriteTail = Task { _ = try? await write.value }
        return write
    }

    private func flushDraft(to store: ProjectStore) async throws {
        try await text?.flush()
        if let text { textSources?.synchronizeTarget(text.editor.document) }
        try await textSources?.flush()
        // Admission is closed by navigation/close callers, so this is a stable final tail.
        // A selection already issued by the old view must finish before navigation or close.
        await selectionWriteTail?.value
        await metadataWriteTail?.value
        if activeDocument?.kind == .text { return }
        if activeDocument?.kind == .video { try await flushVideoCreation(to: store); return }
        if activeDocument?.kind == .audio {
            try await flushAudioCreation(to: store)
            guard await audio?.flushPendingWrites() != false else {
                throw ProjectStoreError.invalidTransition
            }
            return
        }
        guard let documentID = activeDocumentID else { return }
        draftWriter?.cancel()
        await draftWriter?.value
        draftWriter = nil
        // While saving is suspended, programmatic edits must also survive a navigation.
        repeat {
            let version = draftEditVersion
            let updated = try await queueDraftWrite(draft, documentID: documentID, store: store).value
            applyManifest(updated)
            if version == draftEditVersion { break }
        } while self.store === store && activeDocumentID == documentID
        draftSaveFailed = false
    }

    private func loadActiveDocument() {
        pitchResult = nil; pitchResultAssetID = nil; pitchStatus = nil
        parameterEditingErrors.removeAll()
        if let document = activeDocument {
            creatorMode = CreatorMode(document.kind)
            lastDocuments[creatorMode] = document.id
        }
        navigationEpoch &+= 1
        stopVideoPreview()
        if videoCreationDocumentID != activeDocumentID || activeDocument?.videoCreation == nil {
            videoCreationContextID = UUID()
            videoCreationDocumentID = activeDocument?.videoCreation == nil ? nil : activeDocumentID
            videoCreationDraft = activeDocument?.videoCreation
            videoCreationPersistedRevision = videoCreationDraft?.revision
        }
        if audioCreationDocumentID != activeDocumentID || activeDocument?.audioCreation == nil {
            audioCreationContextID = UUID()
            audioCreationTransport.stopPlayback()
            audioCreationDocumentID = activeDocument?.audioCreation == nil ? nil : activeDocumentID
            audioCreationDraft = activeDocument?.audioCreation
            audioCreationPersistedRevision = audioCreationDraft?.revision
        }
        if let value = activeDocument?.textDraft, let session, let backendID = session.textBackendID {
            if text?.editor.document.id != value.id {
                let identity = textContextID
                text = ProjectTextController(document: value, engine: session.engine, backendID: backendID,
                    recordRewrite: { [weak self] candidate in
                        guard let self, self.textContextID == identity, let currentStore = self.store else {
                            throw ProjectStoreError.invalidProject("改写所属项目已关闭；不能写入另一项目。", presentationCode: "project.failure.rewriteProjectClosed")
                        }
                        // One immutable result in the existing asset store; no hidden graph or
                        // automatic publication into a user's workflow, acceptance, or downstream run.
                        _ = try await currentStore.publishWorkflowAsset(data: Data(candidate.replacement.utf8),
                            mediaType: "text/plain", name: self.creationText("project.creation.textRewrite", "Text Rewrite Candidate"), operationID: "d.text.rewrite",
                            request: candidate.request, details: try candidate.executionDetails(),
                            assetID: candidate.runID)
                        guard self.textContextID == identity else { return }
                        self.applyManifest(await currentStore.snapshot()); await self.refreshAssets()
                    }) { [weak self] draft, revision in
                    guard let self, self.textContextID == identity, let currentStore = self.store else {
                        throw ProjectStoreError.invalidProject("文字文档所属项目已关闭。", presentationCode: "project.failure.textDocumentProjectClosed")
                    }
                    let updated = try await currentStore.saveTextDraft(draft, documentID: draft.id, expectedRevision: revision)
                    guard self.textContextID == identity else { return }
                    self.applyManifest(updated)
                }
            }
            if textSourcesEnabled, textSources?.document.id != value.id,
               let notebook = activeDocument?.textSources {
                let identity = textContextID
                do {
                    textSources = try ProjectTextSourcesController(notebook: notebook, document: value,
                        engine: session.engine, backendID: backendID) { [weak self] note, revision, replacement, targetRevision in
                        guard let self, self.textContextID == identity, let currentStore = self.store,
                              let text = self.text, text.editor.document.id == value.id else { throw TextSourcesError.stale }
                        try await text.flush()
                        guard text.editor.document.revision == targetRevision else { throw TextSourcesError.stale }
                        let updated = try await currentStore.saveTextSources(note, documentID: value.id,
                            expectedRevision: revision, expectedDocumentRevision: targetRevision, replacingText: replacement)
                        guard self.textContextID == identity else { return }
                        self.applyManifest(updated)
                        if let replacement { text.synchronizeCommitted(replacement, expectedRevision: targetRevision) }
                    }
                } catch { textSources = nil; report(error, context: "资料问答记录无法打开", contextCode: "state.context.sourceAnswersUnavailable") }
            }
        } else { text = nil; textSources = nil }
        if let manifest { audio?.synchronize(manifest) }
        applyingDraft = true
        defer { applyingDraft = false }
        let value = activeDocument?.draft ?? .init()
        prompt = value.prompt
        randomSeed = value.randomSeed
        seedText = value.seedText
        imageSettings = value.imageSettings
        referenceImageAssetID = value.referenceImageAssetID
        selectedAssetID = activeDocument?.selectedAssetID
        selectionVersion &+= 1
        audio?.resumeAdmissions()
    }

    public func createProject(at url: URL) async {
        guard !isChangingProject else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        guard await closeForProjectChange() else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let candidate = try await ProjectStore.create(at: url, name: url.deletingPathExtension().lastPathComponent, creationNames: creationNames)
            try await activate(candidate, selected: url)
            advanceWorkflowOpening()
        } catch { report(error, context: "无法创建项目", contextCode: "state.context.createProjectFailed") }
    }

    /// Returns the generation of the physically opened project. A partial recovery can change
    /// the visible store without completing this request.
    @discardableResult public func openProject(at url: URL,
        confirmUnsaved: (@MainActor () async -> ProjectSwitchDecision)? = nil) async -> UUID? {
        guard !isChangingProject else { return nil }
        isChangingProject = true
        defer { isChangingProject = false }

        let lease: LocationAccess.Lease
        do { lease = try await access.acquire(selected: url) }
        catch {
            if let store, url.standardizedFileURL.resolvingSymlinksInPath().path == store.rootURL.path {
                report(error, context: "无法恢复项目访问权，请连接磁盘并重新选择项目", contextCode: "state.context.projectAccessRestoreFailed")
            } else if store != nil {
                report(error, context: "无法访问所选项目，请检查磁盘连接和权限", contextCode: "state.context.selectedProjectUnavailable")
            } else {
                report(error, context: "无法打开项目；请连接外置磁盘或重新选择项目", contextCode: "state.context.openProjectFailed")
            }
            return nil
        }
        if let store {
            do {
                if try await store.matchesLocation(lease.url) {
                    // Bookmarks and file pickers can represent the same directory
                    // with different URL values. Use the verified directory and path.
                    if lease.url.path == store.rootURL.path {
                        await access.release(projectLease)
                        projectLease = lease
                        await rememberProject()
                        if !isBusy { await recoverArtifacts(in: store) }
                        return completeProjectOpening(store, lease: lease)
                    }
                    return await relocateOpenProject(store, lease: lease)
                }
            } catch {
                await access.release(lease)
                report(error, context: "无法访问所选项目，请检查磁盘连接和权限", contextCode: "state.context.selectedProjectUnavailable")
                return nil
            }
        }
        guard await closeForProjectChange(confirmUnsaved: confirmUnsaved) else {
            await access.release(lease)
            return nil
        }
        do {
            let candidate = try await ProjectStore.open(at: lease.url, creationNames: creationNames)
            try await activate(candidate, lease: lease)
            return completeProjectOpening(candidate, lease: lease)
        } catch {
            await access.release(lease)
            report(error, context: "无法打开项目；请连接外置磁盘或重新选择项目", contextCode: "state.context.openProjectFailed")
            return nil
        }
    }

    private func completeProjectOpening(_ target: ProjectStore, lease: LocationAccess.Lease) -> UUID? {
        guard store === target, projectLease?.id == lease.id else { return nil }
        advanceWorkflowOpening()
        #if DEBUG
        finderFrameRequest = errorMessage == nil ? FinderOpenTiming.request : nil
        #endif
        return errorMessage == nil ? workflowOpeningID : nil
    }

    public struct LastProject: Sendable, Equatable {
        public enum State: Sendable, Equatable {
            case none, unchecked, restoring, available, offline, needsAuthorization, inUse, replaced, unreadable
        }
        public let name: String?
        public let state: State

        static func failure(_ error: Error, missingVolume: Bool) -> State {
            if missingVolume { return .offline }
            var code: Int?
            if let store = error as? ProjectStoreError {
                switch store {
                case .externalModification: return .replaced
                case .io(_, let key, let arguments):
                    if key == "project.failure.projectAlreadyOpen" { return .inUse }
                    code = arguments["systemCode"].flatMap(Int.init)
                default: break
                }
            } else {
                let ns = error as NSError
                if ns.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(ns.code) {
                    return .needsAuthorization
                }
                if ns.domain == NSPOSIXErrorDomain { code = ns.code }
            }
            if code == Int(EACCES) || code == Int(EPERM) { return .needsAuthorization }
            if code == Int(ENODEV) || code == Int(ENXIO) { return .offline }
            return .unreadable
        }
    }
    public private(set) var lastProject = LastProject(name: nil, state: .none)

    public func restoreLastProject(automatic: Bool = false, current: @MainActor () -> Bool = { true }) async {
        guard manifest == nil, !isInternalWorkspace, !isTemporaryChatWorkspace, !isChangingProject,
              current(), let bookmark = settings.data(forKey: Self.projectBookmarkKey) else { return }
        let entry = recentProjects.first { $0.bookmark == bookmark }
        let prior = lastProject
        isChangingProject = true
        lastProject = .init(name: entry?.name, state: .restoring)
        defer {
            if lastProject.state == .restoring { lastProject = prior }
            isChangingProject = false
        }
        do {
            let lease = try await access.restore(bookmark, withoutMounting: automatic)
            do {
                guard current(), !Task.isCancelled else { throw CancellationError() }
                let candidate = try await ProjectStore.open(at: lease.url, creationNames: creationNames,
                                                             expectedInstanceID: entry?.instanceID)
                guard current(), !Task.isCancelled else {
                    try? await candidate.close()
                    throw CancellationError()
                }
                try await activate(candidate, lease: lease)
                advanceWorkflowOpening()
            } catch {
                await access.release(lease)
                throw error
            }
        } catch {
            guard current(), !Task.isCancelled else { return }
            let missing = await access.volumeMissing(for: bookmark)
            guard current(), !Task.isCancelled else { return }
            lastProject = .init(name: entry?.name, state: LastProject.failure(error, missingVolume: missing))
            if !automatic {
                report(error, context: "上次的项目无法访问；请连接外置磁盘或使用“打开项目”重新定位", contextCode: "state.context.lastProjectUnavailable")
            }
        }
    }

    private func activate(_ candidate: ProjectStore, selected: URL) async throws {
        let lease = try await access.acquire(selected: selected)
        do { try await activate(candidate, lease: lease) }
        catch { await access.release(lease); throw error }
    }

    private func relocateOpenProject(_ previousStore: ProjectStore, lease: LocationAccess.Lease) async -> UUID? {
        // Workflow services retain the Store/runtime that owns their saved and pending
        // results. Replacing only the audio controller would leave a usable-looking
        // workflow attached to closed file descriptors and an obsolete runtime.
        guard workflow == nil, workflowOpenTask == nil, workflowCapture == nil, projectQuick == nil, chat == nil else {
            await access.release(lease)
            reportIssue(WorkflowIssue("流程工作台仍持有当前项目。请先将项目移回原位置，完成录音绑定并保存、关闭项目，再移动后重新打开；现有图稿与原声均保留。", code: "state.notice.relocateWorkflowHeld"))
            return nil
        }
        guard !isRegisteringTextModel, !isRegisteringAudioModel, !isRegisteringVideoModel, text?.hasPendingCandidate != true,
              await prepareOwnedAudioNavigation(), await drainForClose() else {
            audio?.resumeAdmissions()
            await access.release(lease)
            reportIssue(WorkflowIssue("请先完成模型校验并处理文字候选，再重新定位项目。", code: "state.notice.relocatePendingModelOrText"))
            return nil
        }
        await drainVideoPreview()
        await videoCreationWriteTail?.value
        videoCreationContextID = UUID()
        audioCreationTransport.stopPlayback()
        await audioCreationWriteTail?.value
        audioCreationContextID = UUID()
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
                textSources?.rebind(engine: replacement.engine, backendID: backendID)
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

    private func activate(_ candidate: ProjectStore, lease: LocationAccess.Lease) async throws {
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
        textContextID = UUID()
        audioCreationContextID = UUID()
        audioCreationDocumentID = nil
        audioCreationDraft = nil
        text = nil
        textSources = nil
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
            catch { reportIssue(WorkflowIssue("共享计算产物尚未恢复，原文件保留：" + error.localizedDescription, code: "state.notice.sharedResultRecoveryPending", arguments: WorkflowIssue.causeArguments(for: error))) }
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
                    throw WorkflowIssue("快速草稿所属项目已关闭或切换。", code: "state.failure.quickDraftProjectClosedOrChanged")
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
                    musicModelStatus = "旋律器乐模型已恢复并校验 · 近似旋律控制"; musicModelStatusCode = "state.status.musicRestored"
                } catch { await access.release(lease); throw error }
            } catch { musicModelStatus = "旋律器乐模型暂不可用，请重新选择原模型文件夹"; musicModelStatusCode = "state.status.musicUnavailable" }
        } else if createdSession.musicBackendID == nil {
            musicModelStatus = "旋律器乐引擎尚未配置；已有作品仍可查看和导出"; musicModelStatusCode = "state.status.musicEngineMissing"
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

    /// Automatic creation history uses the existing Store and remains open while named projects change.
    public func activateInternalWorkspace(_ candidate: ProjectStore) async throws {
        guard store == nil, !isChangingProject else { throw ProjectStoreError.invalidTransition }
        isChangingProject = true
        defer { isChangingProject = false }
        isInternalWorkspace = true
        let lease = try await access.acquire(selected: candidate.rootURL)
        do {
            try await activate(candidate, lease: lease)
            advanceWorkflowOpening()
        }
        catch { await access.release(lease); throw error }
    }

    public private(set) var temporaryChatSession: ProjectSession?
    public private(set) var isTemporaryChatWorkspace = false
    @ObservationIgnored private var temporaryChatStorage: ChatTemporaryStorage?
    @ObservationIgnored private var changingTemporaryChat = false
    public func startTemporaryChat(in cacheParent: URL) async throws -> ProjectSession {
        if let temporaryChatSession { return temporaryChatSession }
        guard !changingTemporaryChat, !closePending, !isChangingProject, let session, let store else { throw WorkflowIssue("工作区尚未就绪。", code: "state.failure.workspaceNotReady") }
        changingTemporaryChat = true; defer { changingTemporaryChat = false }
        let owned = try await ChatTemporaryStorage.create(in: cacheParent, name: creationText("chat.creation.temporaryWorkspace", "Temporary chat"), creationNames: creationNames)
        // Borrow the current execution owner; never construct a second model engine.
        let borrowed = session.borrowed(artifactStore: session.artifactStore ?? store)
        let child = ProjectSession(sessionFactory: { _ in borrowed }, settings: settings,
            modelLibrary: modelLibrary, audioEnabled: audioEnabled, audioRecordingEnabled: audioRecordingEnabled,
            closeDecision: { .cancel })
        child.creationText = creationText
        child.isTemporaryChatWorkspace = true
        child.temporaryChatStorage = owned
        temporaryChatSession = child // Retain cleanup ownership even if activation fails.
        try await child.activateInternalWorkspace(owned.store)
        guard let chat = child.chat, chat.isLoaded else { throw WorkflowIssue(child.chat?.error ?? "临时会话未打开。", code: child.chat?.errorCode ?? "project.failure.temporaryChatNotOpen", arguments: child.chat?.errorArguments ?? [:]) }
        _ = try chat.newSession(title: creationText("refinement.shell.temporary", "Temporary chat"))
        child.refreshWorkflowModels()
        return child
    }
    public enum TemporaryChatCloseResult: Sendable, Equatable { case notOpen, cleared, closedWithCache }
    @discardableResult public func endTemporaryChat() async throws -> TemporaryChatCloseResult {
        guard !changingTemporaryChat else { throw WorkflowIssue("临时会话正在切换。", code: "state.failure.temporarySessionSwitching") }
        guard let child = temporaryChatSession else { return .notOpen }
        changingTemporaryChat = true; defer { changingTemporaryChat = false }
        child.closePending = true; child.isChangingProject = true
        defer { child.closePending = false; child.isChangingProject = false }
        guard await child.prepareOwnedAudioNavigation() else { throw WorkflowIssue("录音尚未结束；临时材料仍保留。", code: "state.failure.recordingNotFinished") }
        try await child.chat?.discardTemporary()
        guard await child.closeDrainedProject() else { throw WorkflowIssue(child.errorMessage ?? "临时工作区尚未关闭。", code: child.errorCode ?? "state.failure.workspaceNotClosed", arguments: child.errorArguments) }
        let cleared = (try? child.temporaryChatStorage?.discardClosedStore()) == true
        child.temporaryChatStorage = nil
        temporaryChatSession = nil
        return cleared ? .cleared : .closedWithCache
    }

    public var personalChatOwner: (@MainActor () -> ChatController?)?
    private func makeChatController(store candidate: ProjectStore) -> ChatController {
        let controller = ChatController(store: candidate, settings: settings, allowsSubmission: { [weak self] in
            guard let self else { return false }
            return self.store === candidate && !self.closePending && !self.isChangingProject
        }, ownsPersonalMemory: isInternalWorkspace && !isTemporaryChatWorkspace, isTemporary: isTemporaryChatWorkspace, personalMemoryProvider: { [weak self] in self?.personalChatOwner?() }) { [weak self] in
            guard let self, self.store === candidate else { throw WorkflowIssue("聊天所属项目已关闭或切换。", code: "state.failure.chatProjectClosedOrChanged") }
            return try self.makeExplicitOperationServices(allowDrainingQuick: self.chat?.isRunning == true)
        }
        controller.creationText = { [weak self] key, fallback in self?.creationText(key, fallback) ?? fallback }
        return controller
    }

    public func enableProjectQuick() async {
        guard !isInternalWorkspace, projectQuick == nil, let candidate = store, !isChangingProject, !closePending else { return }
        let controller = QuickGenerationController(store: candidate, ownsAdmittedBatch: { [weak self] in self?.store === candidate }, allowsSubmission: { [weak self] in
            guard let self else { return false }
            return self.store === candidate && !self.closePending && !self.isChangingProject
        }) { [weak self] in
            guard let self, self.store === candidate else { throw WorkflowIssue("快速草稿所属项目已关闭或切换。", code: "state.failure.quickDraftProjectClosedOrChanged") }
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

    public var currentStore: ProjectStore? { store }
    public var hasUnsavedDocumentEdits: Bool {
        text?.hasUnsavedEdits == true || textSources?.isDirty == true || audio?.isDirty == true
            || (activeDocument?.kind == .image && (activeDocument?.draft != draft || draftSaveFailed))
            || (audioCreationDraft != nil && audioCreationDraft?.revision != audioCreationPersistedRevision)
            || (videoCreationDraft != nil && videoCreationDraft?.revision != videoCreationPersistedRevision)
    }
    /// Child-editor Save uses the same writers as project navigation, but keeps
    /// the project, runtime and admission owner open. Failures propagate to its gate.
    public func saveDocumentEdits(documentID: UUID, navigationEpoch expectedEpoch: UInt64) async throws {
        guard let owner = store, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              !isChangingProject, !closePending else { throw WorkflowIssue("快速草稿所属项目已关闭或切换。", code: "state.failure.quickDraftProjectClosedOrChanged") }
        if let issue = audio?.navigationBlockIssue { throw issue }
        let textOwner = text, sourceOwner = textSources
        try await textOwner?.flush()
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch else { throw CancellationError() }
        if let textOwner { sourceOwner?.synchronizeTarget(textOwner.editor.document) }
        try await sourceOwner?.flush()
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch else { throw CancellationError() }
        try await flushDraft(to: owner)
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch else { throw CancellationError() }
    }
    /// Explicit continuation from an existing document, without generation or
    /// replacement of either that document or a previously edited Quick draft.
    public func continueDocumentInQuick(documentID: UUID, navigationEpoch expectedEpoch: UInt64) async throws -> String {
        guard let owner = store, let document = activeDocument, document.id == documentID,
              navigationEpoch == expectedEpoch, !isBusy, !isChangingProject, !closePending,
              document.kind == .image || document.kind == .video else {
            throw WorkflowIssue("快速草稿所属项目已关闭或切换。", code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        let capturedImage = draft, capturedVideo = videoCreationDraft, editVersion = draftEditVersion
        let kind: WorkflowModelKind = document.kind == .image ? .image : .video
        let modelIdentity = defaultWorkflowModel(kind), capability = imageCapability
        try await flushDraft(to: owner)
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              draftEditVersion == editVersion, draft == capturedImage, videoCreationDraft == capturedVideo,
              defaultWorkflowModel(kind) == modelIdentity else {
            throw WorkflowIssue("快速草稿所属项目已关闭或切换。", code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        try rememberCurrentWorkflowModels()
        let copy: QuickDraft
        if document.kind == .image {
            let reference: WorkflowAssetReference?
            if let id = capturedImage.referenceImageAssetID { reference = try await owner.pinWorkflowAsset(id) }
            else { reference = nil }
            copy = try QuickProjectDraftTransfer.image(capturedImage, capability: capability,
                modelID: modelIdentity, title: document.name, reference: reference)
        } else {
            guard let capturedVideo else { throw WorkflowIssue("快速记录尚未读取。", code: "state.failure.quickRecordNotLoaded") }
            copy = try QuickProjectDraftTransfer.video(capturedVideo, modelID: modelIdentity, title: document.name)
        }
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              draftEditVersion == editVersion, draft == capturedImage, videoCreationDraft == capturedVideo,
              defaultWorkflowModel(kind) == modelIdentity else {
            throw WorkflowIssue("快速草稿所属项目已关闭或切换。", code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        await enableProjectQuick()
        guard store === owner, activeDocumentID == documentID, navigationEpoch == expectedEpoch,
              draftEditVersion == editVersion, draft == capturedImage, videoCreationDraft == capturedVideo,
              defaultWorkflowModel(kind) == modelIdentity,
              let quick = projectQuick, quick.store === owner else {
            throw WorkflowIssue("快速草稿所属项目已关闭或切换。", code: "state.failure.quickDraftProjectClosedOrChanged")
        }
        let appendedID = try quick.appendProjectDraft(copy)
        // Only this exact append can be opened for Retry Save. Loading an older
        // Quick draft is not evidence that this continuation was applied.
        do { try await quick.flush() }
        catch {
            guard quick.draft?.id == appendedID, quick.saveIssue != nil else { throw error }
        }
        return appendedID
    }
    public func makeExplicitOperationServices() throws -> WorkflowServices {
        try makeExplicitOperationServices(allowDrainingQuick: false)
    }
    private func selectionProvider(_ store: ProjectStore) -> (@MainActor (String, String?) -> WorkflowModelResolution)? {
        guard modelLibrary != nil else { return nil }
        return { [weak self, weak store] operation, manual in
            guard let self, let store, self.store === store else {
                return .init(identity: nil, installation: nil, source: .unresolved, blocker: .unavailable)
            }
            return self.workflowSelection(operation: operation, manual: manual)
        }
    }
    private func makeExplicitOperationServices(allowDrainingQuick: Bool) throws -> WorkflowServices {
        guard let store, let session, !closePending || allowDrainingQuick else { throw WorkflowIssue("工作区尚未准备。", code: "state.failure.workspaceNotPrepared") }
        try rememberCurrentWorkflowModels()
        return WorkflowServices(store: store, session: session, creationText: creationText,
            defaultIdentity: { [weak self] in self?.defaultWorkflowModel($0) ?? "" },
            operationSelection: selectionProvider(store),
            installationBookmark: { [weak self] in self?.workflowInstallationID(for: $0) },
            resolveModel: { [weak self] kind, identity in
                guard let self, self.store === store else { throw WorkflowIssue("工作区已关闭。", code: "state.failure.workspaceClosed") }
                return try await self.resolveWorkflowModel(kind, identity: identity, session: session)
            })
    }

    private func advanceWorkflowOpening() {
        workflowOpeningID = UUID()
        workflowOpenIssue = nil
    }

    /// A visible host requests the workflow for its currently displayed opening.
    public func presentWorkflow(for openingID: UUID) {
        guard openingID == workflowOpeningID else { return }
        _ = startWorkflowOpen()
    }

    public func openWorkflow() async {
        await startWorkflowOpen()?.value
    }

    func openWorkflow(for openingID: UUID) async {
        guard openingID == workflowOpeningID else { return }
        await startWorkflowOpen()?.value
    }

    public func retryWorkflowOpen(for openingID: UUID) async {
        guard openingID == workflowOpeningID else { return }
        await startWorkflowOpen(retrying: true)?.value
    }

    private func startWorkflowOpen(retrying: Bool = false) -> Task<Void, Never>? {
        guard !closePending, !isChangingProject else { return nil }
        if let workflowOpenTask { return workflowOpenTask.task }
        // The caller can use the existing canvas or inspect the existing failure.
        guard workflow == nil, retrying || workflowOpenIssue == nil else { return nil }
        guard let store, let session else {
            workflowOpenIssue = WorkflowIssue("工作区尚未准备。", code: "state.failure.workspaceNotPrepared")
            return nil
        }
        let services = WorkflowServices(store: store, session: session, creationText: creationText,
            defaultIdentity: { [weak self] kind in self?.defaultWorkflowModel(kind) ?? "" },
            operationSelection: selectionProvider(store),
            installationBookmark: { [weak self] in self?.workflowInstallationID(for: $0) },
            resolveModel: { [weak self] kind, identity in
                guard let self, self.store === store else { throw WorkflowIssue("项目已切换。", code: "state.failure.projectChanged") }
                return try await self.resolveWorkflowModel(kind, identity: identity, session: session)
            })
        let controller = WorkflowController(services: services)
        controller.creationText = { [weak self] key, fallback in self?.creationText(key, fallback) ?? fallback }
        controller.externalOperationBusy = { [weak self] in self?.audio?.isBusy == true || self?.workflowRecordingNodeID != nil }
        controller.onChange = { [weak self, weak controller] in
            guard let self, let controller, self.store === store, self.workflow === controller else { return }
            let snapshot = await store.snapshot()
            guard self.store === store, self.workflow === controller,
                  self.manifest?.effectiveInstanceID == snapshot.effectiveInstanceID else { return }
            self.applyManifest(snapshot); await self.refreshAssets()
        }
        let id = UUID()
        workflowOpenIssue = nil
        isOpeningWorkflow = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.workflowOpenTask?.id == id {
                    self.workflowOpenTask = nil
                    self.isOpeningWorkflow = false
                }
            }
            let issue: WorkflowIssue?
            do {
                try await self.readWorkflowController(controller)
                issue = nil
            } catch {
                issue = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(
                    error.localizedDescription, code: "workflow.readOnly.loadFailed",
                    arguments: ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
            }
            await self.finishWorkflowOpen(id, store: store, controller: controller, issue: issue)
        }
        workflowOpenTask = (id, task, nil)
        return task
    }

    private func readWorkflowController(_ controller: WorkflowController) async throws {
        #if DEBUG
        try await loadWorkflowController(controller)
        #else
        await controller.load()
        #endif
        if let issue = workflowLoadIssue(from: controller) { throw issue }
    }

    private func workflowLoadIssue(from controller: WorkflowController) -> WorkflowIssue? {
        // A failed read calls reportIssue. The supported read-only branches
        // return without reporting an error on this new controller.
        guard let message = controller.errorMessage else { return nil }
        return WorkflowIssue(message, code: controller.errorCode ?? controller.readOnlyCode,
            arguments: controller.errorArguments ?? controller.readOnlyArguments ?? [:])
    }

    private func finishWorkflowOpen(_ id: UUID, store: ProjectStore, controller: WorkflowController,
                                    issue: WorkflowIssue?) async {
        var failure = issue
        var initializedManifest: ProjectManifest?
        while workflowOpenTask?.id == id, self.store === store, !Task.isCancelled {
            if closePending {
                // The close drains the writer independently. Its final decision
                // either releases this result or invalidates the old opening.
                await withCheckedContinuation { workflowCloseWaiter = $0 }
                continue
            }
            if let failure {
                workflowOpenIssue = failure
                return
            }
            if initializedManifest == nil, controller.assetCollection == nil, controller.readOnlyReason == nil {
                let write = Task {
                    await controller.initializeAssetCollection()
                    return await store.snapshot()
                }
                workflowOpenTask?.collectionWrite = write
                initializedManifest = await write.value
                failure = workflowLoadIssue(from: controller)
                continue
            }
            workflowOpenTask?.collectionWrite = nil
            if let initializedManifest { applyManifest(initializedManifest) }
            workflow = controller
            await restoreWorkflowDestination(controller)
            guard workflow === controller, self.store === store else { return }
            isOpeningWorkflow = false
            refreshWorkflowModels()
            await checkExplicitModelReadiness(for: openGraphModelIdentities)
            return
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
    private func restoreWorkflowDestination(_ controller: WorkflowController) async {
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
            reportIssue(WorkflowIssue("Could not forget the saved export folder.", code: "state.failure.forgetExportFailed"))
            return false
        }
        guard let key = openedExportKey, let controller = workflow, controller.services.store === store,
              !isChangingProject, !closePending else { return failed() }
        guard !isBusy else {
            reportIssue(WorkflowIssue("Wait until the current operation is complete.", code: "workflow.issue.cancelOrRecoverSave"))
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

    private var workflowInstallations: [String: [ModelID]] = [:]
    private var preferredInstallations: [String: ModelID] = [:]
    private var workflowPreferenceVersion = UUID()

    private func preferenceKey(_ operation: String, quick: Bool) -> String? {
        guard let instance = manifest?.effectiveInstanceID, !isTemporaryChatWorkspace,
              let kind = WorkflowRegistry.standard.operation(operation)?.definition.modelKind else { return nil }
        return "D.Workflow.Selection.v1." + instance.uuidString + (quick ? ".quick." + kind.rawValue : ".project." + operation)
    }

    /// Read the stored intent even when a fixed node masks it or its files are gone.
    public func workflowModelPreference(operation: String, quick: Bool = false) -> String? {
        _ = workflowPreferenceVersion
        return preferenceKey(operation, quick: quick).flatMap { settings.object(forKey: $0) as? String }
    }

    /// Only explicit preference commands write. Never bind an installation or edit
    /// a node/draft here. Clearing a stale preference requires no model access.
    public func preferWorkflowModel(_ identity: String?, operation: String, quick: Bool = false,
                                    isCurrent: @MainActor () -> Bool = { true }) async -> Bool {
        guard let owner = store, let library = modelLibrary,
              let key = preferenceKey(operation, quick: quick) else { return false }
        let previous = workflowModelPreference(operation: operation, quick: quick)
        let version = workflowPreferenceVersion
        func current() -> Bool {
            guard !Task.isCancelled, !isChangingProject, !closePending, !isBusy, store === owner,
                  key == preferenceKey(operation, quick: quick), version == workflowPreferenceVersion,
                  isCurrent() else { return false }
            guard let stored = settings.object(forKey: key) else { return previous == nil }
            return stored is String && (stored as? String) == previous
        }
        guard previous != identity, current() else { return false }
        if let identity {
            let choice = workflowSelection(operation: operation, manual: identity)
            guard !identity.isEmpty, choice.source == .manual, choice.blocker == nil else { return false }
            let bookmarks = WorkflowModelBookmarks(settings: settings)
            do {
                let bound = try bookmarks.installation(for: identity)
                guard bound == preferredInstallations[identity], await verifyPictureTarget(identity) else { return false }
                if let id = choice.installation {
                    let snapshot = await library.snapshot()
                    let files = snapshot.runnableResources(identity: identity)
                    guard snapshot.revision >= modelAvailabilityRevision, files.contains(where: { $0.record.id == id }),
                          bound == id || (bound == nil && files.count == 1) else { return false }
                }
                guard try bookmarks.installation(for: identity) == bound, current(),
                      explicitModelReadiness[identity] == .available,
                      workflowSelection(operation: operation, manual: identity) == choice else { return false }
            } catch { return false }
            settings.set(identity, forKey: key)
        } else { settings.removeObject(forKey: key) }
        workflowPreferenceVersion = UUID()
        return workflowModelPreference(operation: operation, quick: quick) == identity
    }
    public func workflowSelection(operation: String, manual: String? = nil) -> WorkflowModelResolution {
        let project = workflowModelPreference(operation: operation)
        let kind = WorkflowRegistry.standard.operation(operation)?.definition.modelKind
        let preferred = workflowModelPreference(operation: operation, quick: true)
        let verifiedLegacy = Set(explicitModelChoices.compactMap { item -> String? in
            guard item.kind == kind, explicitModelReadiness[item.id] == .available,
                  preferredInstallations[item.id] == nil, workflowInstallations[item.id] == nil else { return nil }
            return item.id
        })
        let all = Set(workflowInstallations.keys).union(verifiedLegacy).union([project, preferred, manual].compactMap { $0 })
        // Keep an applicable withdrawn Quick preference visible to the resolver.
        // Dropping it here would silently choose the only remaining installation.
        let compatible = all.filter {
            WorkflowModelRoutes.draftChoice(operationID: operation, modelID: $0) != nil &&
            (WorkflowModelRoutes.permitsSelection(operationID: operation, modelID: $0) ||
                ($0 == preferred && !WorkbenchModelAvailability.offers(configurationIdentity: $0)))
        }
        let unavailable = Set(explicitModelReadiness.compactMap { key, value in
            value == .available || value == .unknown ? nil : key
        })
        return .resolve(manual: manual, project: project, quick: preferred, compatible: compatible,
                        installations: workflowInstallations, selected: preferredInstallations, unavailable: unavailable,
                        verifiedLegacy: verifiedLegacy)
    }

    private func defaultWorkflowModel(_ kind: WorkflowModelKind) -> String {
        switch kind {
        case .text: textReference.map { "text:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
        case .music: musicReference.map { "music:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
        case .video: videoReference.map { "video:" + ($0.revision ?? $0.directory.lastPathComponent) } ?? ""
        case .pitch: pitchModelIdentity
        case .image: selectedModelRevision.map { "image:" + $0 } ?? modelLease.map { "image:" + $0.url.lastPathComponent } ?? ""
        }
    }
    private func rememberCurrentWorkflowModels() throws {
        let bookmarks = WorkflowModelBookmarks(settings: settings)
        for (kind, ref, lease) in [(WorkflowModelKind.music, musicReference, musicModelLease), (.video, videoReference, videoModelLease)] {
            if let ref, let lease {
                let identity = kind.rawValue + ":" + (ref.revision ?? ref.directory.lastPathComponent)
                if try bookmarks.installation(for: identity) == nil,
                   try !bookmarks.entries().contains(where: { $0.identity == identity && $0.kind == kind }) {
                    try bookmarks.remember(identity: identity, kind: kind, name: ref.directory.lastPathComponent, bookmark: lease.bookmark)
                }
            }
        }
        if let ref = textReference, let lease = textModelLease,
           try bookmarks.installation(for: "text:" + (ref.revision ?? ref.directory.lastPathComponent)) == nil,
           try !bookmarks.entries().contains(where: { $0.identity == "text:" + (ref.revision ?? ref.directory.lastPathComponent) }) {
            try bookmarks.remember(identity: "text:" + (ref.revision ?? ref.directory.lastPathComponent),
                kind: .text, name: ref.directory.lastPathComponent, bookmark: lease.bookmark)
        }
        if let id = selectedModelID, let revision = selectedModelRevision,
           try bookmarks.installation(for: "image:" + revision) == nil,
           try !bookmarks.entries().contains(where: { $0.identity == "image:" + revision }) {
            try bookmarks.rememberInstallation(identity: "image:" + revision, id: id)
        }
        if modelLibrary == nil, let lease = modelLease,
           try !bookmarks.entries().contains(where: { $0.identity == defaultWorkflowModel(.image) }) {
            try bookmarks.remember(identity: defaultWorkflowModel(.image), kind: .image,
                name: lease.url.lastPathComponent, bookmark: lease.bookmark)
        }
    }
    private func resolveWorkflowModel(_ kind: WorkflowModelKind, identity: String, session: WorkbenchSession) async throws -> WorkflowModelBinding {
        guard !identity.isEmpty else { throw WorkflowIssue("请为此节点选择已安装模型。", code: "state.failure.installedModelRequiredForNode") }
        if let installation = try WorkflowModelBookmarks(settings: settings).installation(for: identity) {
            guard let library = modelLibrary else { throw WorkflowIssue("模型库当前不可用；未改用其他目录。", code: "state.failure.modelLibraryUnavailable") }
            return try await resolveInstalledWorkflowModel(installation, kind: kind, identity: identity, session: session, library: library)
        }
        if let library = modelLibrary,
           !(try WorkflowModelBookmarks(settings: settings).entries()).contains(where: { $0.identity == identity && $0.kind == kind }) {
            let matches = await library.snapshot().runnableResources(identity: identity)
            guard matches.count <= 1 else { throw WorkflowIssue("Multiple file records exist for this model.", code: "modelManagement.multipleFiles") }
            if let resource = matches.first {
                let binding = try await resolveInstalledWorkflowModel(resource.record.id, kind: kind, identity: identity, session: session, library: library)
                do { try await binding.validateLegacyReference(false); return binding }
                catch { await binding.release(); throw error }
            }
        }
        if let adapter = session.modelAdapters.first(where: { $0.kind == kind && $0.identity == identity }) {
            guard let entry = try WorkflowModelBookmarks(settings: settings).entries().first(where: { $0.identity == identity && $0.kind == kind }) else {
                throw WorkflowIssue("此模型的本地目录尚未登记。", code: "state.failure.localModelDirectoryNotRegistered")
            }
            let lease = try await access.restore(entry.bookmark)
            do {
                let reference = try await adapter.validateModel(lease.url)
                try await modelLibrary?.checkKnownResourceRegistration(reference)
                guard reference.revision == adapter.modelRevision,
                      reference.directory.isFileURL,
                      reference.directory.standardizedFileURL == lease.url.standardizedFileURL,
                      CompiledTextRegistration.identity(identity)?.accepts(adapter) != false else { throw WorkflowIssue("模型固定版本与所选身份不符。", code: "state.failure.fixedModelVersionIdentityMismatch") }
                let access = self.access
                return .init(identity: identity, reference: reference, backendID: adapter.backendID,
                    operationID: adapter.operationID, textCapability: adapter.textCapability, imageRecipe: adapter.imageRecipe,
                    release: { await access.release(lease) })
            } catch { await access.release(lease); throw error }
        }
        if kind == .pitch, session.pitchModel != nil {
            guard let ref = session.pitchModel, let backend = session.pitchBackendID,
                  identity == "pitch:" + (ref.revision ?? ref.directory.lastPathComponent) else {
                throw WorkflowIssue("指定音高识别资源未准备，不能改用其他模型。", code: "state.failure.exactPitchResourceNotPrepared")
            }
            return .init(identity: identity, reference: ref, backendID: backend)
        }
        if kind == .image, let library = modelLibrary {
            let records = await library.snapshot().records.filter { "image:" + $0.revision == identity }
            // Installation IDs stay private. Do not silently select among ambiguous copies.
            let installation = try WorkflowModelBookmarks(settings: settings).installation(for: identity)
            let selected = records.first { $0.id == installation }
            guard let record = selected ?? (installation == nil && records.count == 1 ? records.first : nil) else { throw WorkflowIssue("指定图像模型缺失或有多个副本，请明确选择。", code: "state.failure.imageModelMissingOrAmbiguous") }
            return try await resolveInstalledWorkflowModel(record.id, kind: kind, identity: identity,
                                                           session: session, library: library)
        }
        let entries = try WorkflowModelBookmarks(settings: settings).entries()
        guard let entry = entries.first(where: { $0.identity == identity && $0.kind == kind }) else {
            throw WorkflowIssue("指定模型未登记或授权不可用；不会改用当前模型。", code: "state.failure.exactModelRegistrationOrAccessUnavailable")
        }
        let lease = try await access.restore(entry.bookmark)
        do {
            let reference: ModelReference
            let backend: String
            var videoRecipe: WorkflowVideoRecipe?
            if kind == .text {
                guard let validator = session.validateTextModel, let id = session.textBackendID else { throw WorkflowIssue("文字实现未安装。", code: "state.failure.textImplementationNotInstalled") }
                reference = try await validator(lease.url); backend = id
            } else if kind == .music {
                guard let validate = session.validateMusicModel, let id = session.musicBackendID else { throw WorkflowIssue("MRT2 实现未安装。", code: "state.failure.mrt2ImplementationNotInstalled") }
                reference = try await validate(lease.url); backend = id
            } else if kind == .video {
                if let adapter = session.videoAdapters.first(where: { "video:" + $0.modelIdentity == identity }) {
                    reference = try await adapter.validateModel(lease.url); backend = adapter.backendID
                    videoRecipe = WorkflowVideoRecipe(profile: adapter.profile)
                } else {
                    guard let validate = session.validateVideoModel, let id = session.videoBackendID else { throw WorkflowIssue("指定视频实现未安装。", code: "state.failure.videoImplementationNotInstalled") }
                    reference = try await validate(lease.url); backend = id
                }
            } else {
                try await session.validateModel(lease.url)
                reference = .init(directory: lease.url); backend = session.backendID
            }
            try await modelLibrary?.checkKnownResourceRegistration(reference)
            guard kind.rawValue + ":" + (reference.revision ?? lease.url.lastPathComponent) == identity else { throw WorkflowIssue("模型文件与冻结身份不符。", code: "state.failure.modelFilesFrozenIdentityMismatch") }
            let access = self.access
            return .init(identity: identity, reference: reference, backendID: backend,
                imageRecipe: kind == .image ? .klein(capability: session.imageCapability) : nil,
                videoRecipe: videoRecipe,
                release: { await access.release(lease) })
        } catch { await access.release(lease); throw error }
    }
    /// A selected installation owns the lease for every modality. Failure is not
    /// permission to fall back to a remembered directory or another copy.
    private func resolveInstalledWorkflowModel(_ id: ModelID, kind: WorkflowModelKind, identity: String,
                                               session: WorkbenchSession, library: ModelLibrary) async throws -> WorkflowModelBinding {
        let entry = try await library.catalogEntry(for: id)
        let lease = try await library.acquire(id)
        do {
            let isFixedPitch = kind == .pitch && ModelCatalog.isPitch(entry)
                && lease.reference.revision == ModelCatalog.pitchSourceRevision && identity == ModelCatalog.pitchIdentity
            guard isFixedPitch || identity == kind.rawValue + ":" + (lease.reference.revision ?? "") else { throw WorkflowIssue("安装记录与节点的固定模型身份不符。", code: "state.failure.installationNodeModelIdentityMismatch") }
            let reference: ModelReference
            let backendID: String
            var operationID: String?, textCapability: TextExecutionCapability?, imageRecipe: WorkflowImageRecipe?, videoRecipe: WorkflowVideoRecipe?
            if let adapter = session.modelAdapters.first(where: { $0.identity == identity && $0.kind == kind }) {
                if let text = CompiledTextRegistration.identity(identity) {
                    guard text.matches(entry), text.accepts(adapter) else {
                        throw WorkflowIssue("Incompatible model", code: "workflow.issue.modelCapabilityMismatch")
                    }
                }
                if kind == .image {
                    guard entry.workflowIdentity == identity, entry.workflowProfileID == adapter.operationID else {
                        throw WorkflowIssue("安装记录与节点的固定模型身份不符。", code: "state.failure.installationNodeModelIdentityMismatch")
                    }
                }
                reference = try await adapter.validateModel(lease.reference.directory)
                guard reference.directory.isFileURL,
                      reference.directory.standardizedFileURL.path == lease.reference.directory.standardizedFileURL.path else {
                    throw WorkflowIssue("执行引擎验证的版本与安装目录不符。", code: "state.failure.executionEngineInstallationVersionMismatch")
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
            } else { throw WorkflowIssue("已取得模型文件，但此应用尚未准备对应的执行引擎。", code: "state.failure.modelExecutionEngineNotPrepared") }
            guard reference.directory.isFileURL,
                  reference.directory.standardizedFileURL.path == lease.reference.directory.standardizedFileURL.path,
                  reference.installationID == nil || reference.installationID == lease.modelID.rawValue,
                  isFixedPitch ? reference.revision == PitchAnalysisRequest.modelSHA256
                    : reference.revision == lease.reference.revision else { throw WorkflowIssue("执行引擎验证的版本与安装目录不符。", code: "state.failure.executionEngineInstallationVersionMismatch") }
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
    @ObservationIgnored private var workflowInstallationSelection = UUID()
    public func workflowInstallationID(for identity: String?) -> ModelID? {
        guard let identity else { return nil }
        return try? WorkflowModelBookmarks(settings: settings).installation(for: identity)
    }
    public func selectWorkflowInstallation(id: ModelID,
        validateTarget: @MainActor (WorkflowModelChoice) throws -> Void = { _ in }) async throws -> WorkflowModelChoice {
        guard let library = modelLibrary, let session, let owner = store, !isChangingProject, !closePending else {
            throw WorkflowIssue("请先打开项目，再选择模型。", code: "state.failure.openProjectBeforeModelSelection")
        }
        let selection = UUID(); workflowInstallationSelection = selection
        try Task.checkCancellation()
        let entry = try await library.catalogEntry(for: id)
        let inventory = await library.snapshot()
        let execution = inventory.resources.first { $0.record.id == id }?.control
        let kind: WorkflowModelKind
        if execution?.role == .execution { kind = .video }
        else if let operation = entry.workflowProfileID,
                let known = WorkflowRegistry.standard.operation(operation)?.definition.modelKind { kind = known }
        else { throw WorkflowIssue("模型文件仍需准备，尚不能绑定执行操作。", code: "state.failure.modelFilesRequirePreparation") }
        let identity = kind == .pitch && ModelCatalog.isPitch(entry) ? ModelCatalog.pitchIdentity
            : kind.rawValue + ":" + (execution?.executionRevision ?? entry.revision)
        let binding = try await resolveInstalledWorkflowModel(id, kind: kind, identity: identity, session: session, library: library)
        await binding.release()
        let installationSnapshot = await library.checkAvailability(ids: [id])
        try Task.checkCancellation()
        guard workflowInstallationSelection == selection else { throw CancellationError() }
        // A newer removal/unavailability observation can arrive while snapshot()
        // returns across the actor boundary. Do not resurrect that installation.
        guard installationSnapshot.revision >= modelAvailabilityRevision else { throw CancellationError() }
        guard store === owner, !isChangingProject, !closePending else { throw WorkflowIssue("校验期间项目已切换，未改变模型选择。", code: "state.failure.projectChangedDuringModelValidation") }
        guard installationSnapshot.records.contains(where: { $0.id == id && $0.registrationState == .registered && $0.state == .installed && $0.availability == .available }) else {
            throw WorkflowIssue("校验期间模型安装已改变，请重新选择。", code: "state.failure.installationChangedDuringValidation")
        }
        let choice = WorkflowModelChoice(id: identity, kind: kind, displayName: entry.title)
        // Recheck the caller's captured node/draft before mutating the shared
        // identity-to-copy preference. No suspension follows this validation.
        try validateTarget(choice)
        try WorkflowModelBookmarks(settings: settings).rememberInstallation(identity: identity, id: id)
        explicitModelChoices.removeAll { $0.id == identity }; explicitModelChoices.append(choice)
        // This exact installation has just passed the real resolver and its lease
        // was released. Presentation becomes current without a second full scan.
        modelReadinessGeneration = UUID()
        modelAvailabilityRevision = max(modelAvailabilityRevision, installationSnapshot.revision)
        preferredInstallations[identity] = id
        workflowInstallations[identity] = installationSnapshot.runnableResources(identity: identity).map { $0.record.id }
        rememberModelAvailability(identity: identity, installation: id, snapshot: installationSnapshot)
        explicitModelReadiness[identity] = .available; modelIssue(nil, identity: identity)
        if let record = installationSnapshot.records.first(where: { $0.id == id }),
           let stamps = try? WorkflowModelReadiness.stamps(for: record, in: installationSnapshot) {
            WorkflowModelReadiness.rememberSuccess(.init(library: ObjectIdentifier(library), installation: id,
                                                         identity: identity), stamps: stamps)
        }
        refreshWorkflowModels()
        return choice
    }
    public func prepareWorkflowVideo(id: ModelID, in parent: URL) async throws -> WorkflowModelChoice {
        guard let library = modelLibrary, let owner = store, session != nil, !isChangingProject, !closePending else {
            throw WorkflowIssue("请先打开项目，再准备模型。", code: "state.failure.openProjectBeforeModelPreparation")
        }
        let prepared = try await library.prepareVideo(id, in: parent)
        try Task.checkCancellation()
        guard store === owner, !isChangingProject, !closePending else {
            throw WorkflowIssue("项目已切换；执行包已保留在 \(prepared.path)，未改变新项目。", code: "state.failure.projectChangedPreparedPackageRetained", arguments: ["path": String(describing: prepared.path)])
        }
        return try await registerExplicitModel(at: prepared, kind: .video)
    }
    /// Registration has explicit identity and does not depend on a selected graph node.
    public func registerExplicitModel(at url: URL, kind: WorkflowModelKind, preserveExistingBinding: Bool = false) async throws -> WorkflowModelChoice {
        try await registerExplicitModel(at: url, kind: kind, preserveExistingBinding: preserveExistingBinding, beforeReplacing: nil)
    }

    private func registerExplicitModel(at url: URL, kind: WorkflowModelKind, preserveExistingBinding: Bool,
                                      beforeReplacing: ((String) throws -> Void)?) async throws -> WorkflowModelChoice {
        func checkBinding(_ identity: String) throws {
            try Task.checkCancellation()
            guard WorkbenchModelAvailability.offers(configurationIdentity: identity) else {
                throw WorkflowIssue("This model is unavailable.", code: "model.availability.notInThisVersion")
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
                throw WorkflowIssue("This exact configuration already has a binding. The existing selection is preserved. Use the fixed catalog to register another resource copy, then select it explicitly.", code: "state.failure.exactConfigurationAlreadyBound")
            }
        }
        guard let session, let owner = store, !isChangingProject, !closePending else { throw WorkflowIssue("工作区未就绪。", code: "state.failure.workspaceNotReadyBrief") }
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
                        guard reference.revision == adapter.modelRevision else { throw WorkflowIssue("模型校验返回了错误身份。", code: "state.failure.modelValidationIdentityMismatch") }
                        matches.append((adapter, reference))
                    } catch is CancellationError { throw CancellationError() }
                    catch { /* A non-matching fixed manifest is not an execution fallback. */ }
                }
                guard matches.count <= 1 else { throw WorkflowIssue("模型目录匹配多个身份，不能猜测。", code: "state.failure.modelDirectoryIdentityAmbiguous") }
                if let (adapter, _) = matches.first {
                    guard store === owner, !closePending else { throw WorkflowIssue("工作区已切换。", code: "state.failure.workspaceChanged") }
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
            let id = try await library.registerExisting(at: url)
            let lease = try await library.acquire(id)
            identity = "image:" + (lease.reference.revision ?? id.description)
            await library.release(lease)
            guard store === owner, !closePending else { throw WorkflowIssue("工作区已切换。", code: "state.failure.workspaceChanged") }
            try checkBinding(identity)
            try WorkflowModelBookmarks(settings: settings).rememberInstallation(identity: identity, id: id)
        } else {
            let lease = try await access.acquire(selected: url)
            do {
                let revision: String?
                switch kind {
                case .text:
                    guard let validate = session.validateTextModel else { throw WorkflowIssue("文字实现未安装。", code: "state.failure.textImplementationNotInstalled") }
                    revision = try await validate(lease.url).revision
                case .music:
                    guard let validate = session.validateMusicModel else { throw WorkflowIssue("MRT2 实现未安装。", code: "state.failure.mrt2ImplementationNotInstalled") }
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
                            throw WorkflowIssue("视频资源包未匹配唯一的已安装实现；请检查模型版本与配方。", code: "state.failure.videoResourceImplementationAmbiguous")
                        }
                        revision = value.revision
                        displayName = WorkflowVideoRecipe(profile: adapter.profile).displayName
                    } else {
                        guard let validate = session.validateVideoModel else { throw WorkflowIssue("T2V 实现未安装。", code: "state.failure.t2vImplementationNotInstalled") }
                        revision = try await validate(lease.url).revision
                    }
                case .pitch: throw WorkflowIssue("所选目录未通过 SwiftF0 固定版本校验，未改变模型选择。", code: "state.failure.swiftF0DirectoryValidationFailed")
                case .image: try await session.validateModel(lease.url); revision = nil
                }
                try Task.checkCancellation()
                guard store === owner, !isChangingProject, !closePending else { throw WorkflowIssue("工作区已切换。", code: "state.failure.workspaceChanged") }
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
    public private(set) var explicitModelChoices: [WorkflowModelChoice] = []
    public var selectedWorkflowImageIdentity: String? { selectedModelRevision.map { "image:" + $0 } }
    /// Shared by the native panel and its asynchronous completion. Registration
    /// keeps its existing idle requirement; selecting a registered model does not.
    public func checkWorkflowModelRegistration(target: WorkflowModelSelectionTarget, controller: WorkflowController) throws {
        guard workflow === controller, !isChangingProject, !closePending else {
            throw WorkflowIssue("项目已关闭或切换，模型未绑定到其他项目。", code: "state.failure.projectChangedModelNotRebound")
        }
        guard !isBusy else {
            throw WorkflowIssue("当前任务正在运行或保存，请结束后再登记模型目录；已登记模型仍可用于编辑副本。", code: "state.failure.finishTaskBeforeModelRegistration")
        }
        guard controller.allowsSelection(target) else {
            throw WorkflowIssue("目标节点已改变，模型未绑定到其他节点。", code: "state.failure.nodeChangedModelNotRebound")
        }
    }
    public func checkWorkflowModelSelection(target: WorkflowModelSelectionTarget, controller: WorkflowController) throws {
        guard workflow === controller, !isChangingProject, !closePending else {
            throw WorkflowIssue("项目已关闭或切换，模型未绑定到其他项目。", code: "state.failure.projectChangedModelNotRebound")
        }
        guard controller.allowsSelection(target) else {
            throw WorkflowIssue("目标节点已改变，模型未绑定到其他节点。", code: "state.failure.nodeChangedModelNotRebound")
        }
    }
    public func registerWorkflowModel(at url: URL, target: WorkflowModelSelectionTarget, controller: WorkflowController) async {
        var registered = false
        do {
            try checkWorkflowModelRegistration(target: target, controller: controller)
            let choice = try await registerExplicitModel(at: url, kind: target.kind, preserveExistingBinding: false) { identity in
                try self.checkWorkflowModelRegistration(target: target, controller: controller)
                try target.validateSelection(identity)
            }
            registered = true
            try checkWorkflowModelRegistration(target: target, controller: controller)
            controller.bindModel(choice.id, to: target)
        } catch {
            // Keep feedback with the controller that owned the panel, never the
            // newly opened project. A successfully registered resource is retained.
            if registered {
                controller.reportIssue(WorkflowIssue("模型已登记，但节点未绑定：\(error.localizedDescription) 请稍后从已登记模型中选择。",
                    code: "state.model.addedNotBound", arguments: WorkflowIssue.causeArguments(for: error)))
            } else { controller.reportIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
        }
    }
    public func bindSelectedWorkflowModel() {
        refreshWorkflowModels()
        guard let controller = workflow, let target = controller.modelSelectionTarget() else { return }
        let id = defaultWorkflowModel(target.kind)
        if !id.isEmpty { controller.bindModel(id, to: target) }
    }
    public enum QuickUnavailableReason: Sendable, Equatable {
        case notOffered, incompatibleOperation, unsupportedInputs, orderedMessagesUnavailable
    }

    public func supportsQuick(operationID: String, identity: String, category: QuickCategory, conversation: Bool) -> Bool {
        quickUnavailableReason(operationID: operationID, identity: identity, category: category, conversation: conversation) == nil
    }

    public func quickUnavailableReason(operationID: String, identity: String, category: QuickCategory, conversation: Bool) -> QuickUnavailableReason? {
        guard WorkbenchModelAvailability.offers(configurationIdentity: identity) else { return .notOffered }
        guard let definition = WorkflowRegistry.standard.operation(operationID)?.definition,
              definition.quickCategory == category,
              category != .audio || definition.quickAudio != nil,
              WorkflowModelRoutes.draftChoice(operationID: operationID, modelID: identity) != nil else { return .incompatibleOperation }
        // Existing controls can supply text, individual media assets, and declared
        // media lists. Required generic records/collections stay in the workflow.
        let media: Set<WorkflowDataKind> = [.image, .video, .audio, .text]
        guard definition.inputs.filter(\.required).allSatisfy({ port in
            port.kinds.contains(.text) || !Set(port.kinds).isDisjoint(with: media) || port.assetListKind.map(media.contains) == true
        }) else { return .unsupportedInputs }
        if conversation, session?.modelAdapters.first(where: { $0.operationID == operationID && $0.identity == identity })?.textCapability?.supportsOrderedMessages != true {
            return .orderedMessagesUnavailable
        }
        return nil
    }
    public private(set) var explicitModelReadiness: [String: SharedLibraryReadiness] = [:]
    public private(set) var explicitModelIssues: [String: String] = [:]
    public private(set) var explicitModelIssueCodes: [String: String] = [:]
    public private(set) var explicitModelIssueArguments: [String: [String: String]] = [:]
    private func modelIssue(_ issue: WorkflowIssue?, identity: String) {
        explicitModelIssues[identity] = issue?.reason
        explicitModelIssueCodes[identity] = issue?.code
        explicitModelIssueArguments[identity] = issue?.arguments
    }
    public private(set) var explicitModelChecking: Set<String> = []
    @ObservationIgnored private var modelReadinessGeneration = UUID()
    @ObservationIgnored private var modelReadinessRequests: [String: UUID] = [:]
    @ObservationIgnored private var modelAvailabilityRevision: UInt64 = 0
    /// One memory-only observation per current explicit installation binding.
    /// Pruned with that binding set and cleared on project changes; no file I/O,
    /// progress, lease counters or last-access timestamps participate.
    private struct ModelAvailabilityObservation: Equatable {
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
    @ObservationIgnored private var modelAvailabilityObservations: [String: ModelAvailabilityObservation] = [:]
    @ObservationIgnored private var unboundModelAvailabilityObservations: [String: [ModelAvailabilityObservation]] = [:]
    private func rememberModelAvailability(identity: String, installation: ModelID, snapshot: ModelLibrarySnapshot) {
        modelAvailabilityObservations[identity] = .init(installation: installation,
            record: snapshot.records.first { $0.id == installation },
            control: snapshot.resources.first { $0.record.id == installation }?.control)
    }
    /// Only dependencies of the currently open graph are requested by the host.
    /// Nested control bodies and pinned tool bodies belong to that graph.
    public var openGraphModelIdentities: Set<String> {
        guard let controller = workflow, let graph = controller.rootGraph else { return [] }
        var result = Set<String>(), visitedTools = Set<String>()
        func visit(_ graph: WorkflowGraph, depth: Int) {
            guard depth <= 16 else { return }
            for node in graph.nodes {
                if WorkflowRegistry.standard.operation(node.operationID)?.definition.modelKind != nil {
                    let identity = node.parameters["modelID"]?.string ?? ""
                    let required = identity.isEmpty ? (workflowSelection(operation: node.operationID).identity ?? "") : identity
                    if !required.isEmpty { result.insert(required) }
                }
                switch node.control {
                case .some(.branch(_, let yes, let no)): visit(yes, depth: depth + 1); visit(no, depth: depth + 1)
                case .some(.map(let body, _)), .some(.loop(let body, _, _, _)): visit(body, depth: depth + 1)
                case .some(.invoke(let reference)):
                    let key = reference.id.uuidString + ":\(reference.version):" + reference.digest
                    guard visitedTools.insert(key).inserted,
                          let tool = controller.tools.first(where: { $0.id == reference.id && $0.version == reference.version &&
                              (try? WorkflowPlanCompiler.digest($0)) == reference.digest }) else { continue }
                    visit(tool.graph, depth: depth + 1)
                case nil: break
                }
            }
        }
        visit(graph, depth: 0)
        return result
    }
    /// Installation state can revoke an earlier readiness observation. It cannot
    /// grant execution: only the real resolver above can validate an installation.
    public func observeModelAvailability(_ snapshot: ModelLibrarySnapshot, demanded: Set<String>? = nil) {
        observeModelAvailability(snapshot, demanded: demanded, deferringChecks: [])
    }
    private func observeModelAvailability(_ snapshot: ModelLibrarySnapshot, demanded: Set<String>?,
                                          deferringChecks: Set<String>) {
        guard snapshot.revision >= modelAvailabilityRevision else { return }
        modelAvailabilityRevision = snapshot.revision
        do {
            let bookmarks = WorkflowModelBookmarks(settings: settings)
            let identities = try bookmarks.installationIdentities()
            modelAvailabilityObservations = modelAvailabilityObservations.filter { identities.contains($0.key) }
            let legacy = Set(try bookmarks.entries().map(\.identity))
            var choices = [String: [ModelID]](), selected = [String: ModelID]()
            for entry in snapshot.catalog {
                guard let id = entry.workflowIdentity, !legacy.contains(id) else { continue }
                if !WorkbenchModelAvailability.offers(catalogID: entry.id) {
                    // A withdrawn adapter is absent from the session. Preserve the
                    // exact historical installation without adding a runnable copy.
                    selected[id] = try bookmarks.installation(for: id)
                    continue
                }
                guard let session,
                      session.modelAdapters.contains(where: { $0.identity == id })
                      || session.videoAdapters.contains(where: { "video:" + $0.modelIdentity == id })
                      || WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: id)
                      || (entry.workflowProfileID == "d.model.language" && session.validateTextModel != nil)
                      || (entry.workflowProfileID == "d.music.generate" && session.validateMusicModel != nil)
                      || (entry.workflowProfileID == "d.video.generate" && session.validateVideoModel != nil) else { continue }
                choices[id] = snapshot.runnableResources(identity: id).map { $0.record.id }
                if let installation = try bookmarks.installation(for: id) { selected[id] = installation }
            }
            if workflowInstallations != choices { workflowInstallations = choices }
            if preferredInstallations != selected { preferredInstallations = selected }
            let demands = demanded ?? openGraphModelIdentities
            let currentUnbound = Set(snapshot.catalog.compactMap(\.workflowIdentity)).subtracting(identities).subtracting(legacy)
            unboundModelAvailabilityObservations = unboundModelAvailabilityObservations.filter { currentUnbound.contains($0.key) }
            for entry in snapshot.catalog {
                guard let identity = entry.workflowIdentity, !identities.contains(identity), !legacy.contains(identity) else { continue }
                let ready = snapshot.runnableResources(identity: identity)
                let observations = snapshot.resources.filter { $0.record.catalogID == entry.id }.sorted { $0.id.description < $1.id.description }
                    .map { ModelAvailabilityObservation(installation: $0.record.id, record: $0.record, control: $0.control) }
                // Progress/lease timestamps never reset an execution failure or
                // propagate through the entire graph. Only file-state changes do.
                let previous = unboundModelAvailabilityObservations[identity]
                guard previous != observations else { continue }
                unboundModelAvailabilityObservations[identity] = observations
                let supported = session.map { session in
                    session.modelAdapters.contains { $0.identity == identity }
                    || session.videoAdapters.contains { "video:" + $0.modelIdentity == identity }
                    || (WorkflowModelRoutes.usesPrimaryImageBackend(entry, identity: identity))
                    || (entry.workflowProfileID == "d.model.language" && session.validateTextModel != nil)
                    || (entry.workflowProfileID == "d.music.generate" && session.validateMusicModel != nil)
                    || (entry.workflowProfileID == "d.video.generate" && session.validateVideoModel != nil)
                } ?? false
                let state: SharedLibraryReadiness = !supported ? .unsupported : (ready.count == 1 ? .unknown : (ready.isEmpty ? .unprepared : .unavailable))
                if explicitModelReadiness[identity] != state { explicitModelReadiness[identity] = state }
                modelIssue(ready.count > 1 ? WorkflowIssue("Multiple file records exist for this model.", code: "state.model.multipleFiles") : nil, identity: identity)
                modelReadinessRequests[identity] = nil
                explicitModelChecking.remove(identity)
                if supported, ready.count == 1, !deferringChecks.contains(identity), previous != nil || demands.contains(identity) {
                    // One coordinated demand after a durable installation change,
                    // not a node/view task and never a progress/asset refresh timer.
                    Task { [weak self] in await self?.checkExplicitModelReadiness(for: [identity]) }
                }
            }
            for identity in identities {
                guard let id = try bookmarks.installation(for: identity) else { continue }
                let record = snapshot.records.first { $0.id == id }
                let observation = ModelAvailabilityObservation(installation: id, record: record,
                    control: snapshot.resources.first { $0.record.id == id }?.control)
                let previous = modelAvailabilityObservations.updateValue(observation, forKey: identity)
                let installed = record?.registrationState == .registered && record?.state == .installed && record?.availability == .available
                // A recovered copy reopens preparation/selection, never execution.
                // An unchanged ready snapshot must preserve real adapter failures.
                guard previous != observation, !installed || previous != nil else { continue }
                // A resource change invalidates only its own demand. Unrelated
                // progress/unavailability cannot cancel another model's admission.
                if let library = modelLibrary {
                    WorkflowModelReadiness.invalidate(.init(library: ObjectIdentifier(library), installation: id,
                                                            identity: identity))
                }
                modelReadinessRequests[identity] = nil
                explicitModelChecking.remove(identity)
                explicitModelReadiness[identity] = installed ? .unknown : (record?.state == .preparationRequired ? .unprepared : .unavailable)
                if installed { modelIssue(nil, identity: identity) }
                else if let record, let raw = record.error {
                    modelIssue(WorkflowIssue(raw, code: record.errorCode, arguments: record.errorArguments ?? [:]), identity: identity)
                } else {
                    let preparing = record?.state == .preparationRequired
                    modelIssue(WorkflowIssue(preparing ? "模型原始文件已校验，仍需准备执行引擎。" : "模型安装已不可用，请在模型库检查。",
                        code: preparing ? "state.model.preparationRequired" : "state.model.installationUnavailable"), identity: identity)
                }
                if installed, !deferringChecks.contains(identity) { Task { [weak self] in await self?.checkExplicitModelReadiness(for: [identity]) } }
            }
        } catch { workflow?.reportIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    private func workflowBindingMatches(_ choice: WorkflowModelChoice, installation: ModelID?, bookmark: Data?) -> Bool {
        do {
            let bookmarks = WorkflowModelBookmarks(settings: settings)
            guard try bookmarks.installation(for: choice.id) == installation else { return false }
            if installation != nil { return true }
            let current = try bookmarks.entries().first { $0.identity == choice.id && $0.kind == choice.kind }
            return current?.bookmark == bookmark
        } catch { return false }
    }
    /// Passing identities requests only visible Quick/graph dependencies. The
    /// no-argument form is the deliberate full-library inspection.
    public func checkExplicitModelReadiness(for identities: Set<String>? = nil) async {
        await checkExplicitModelReadiness(for: identities, onVerified: { _ in })
    }

    /// Canvas transfers have no connected inputs. Check the injected recipe on
    /// a bound copy before leasing or validating any model directory.
    private func supportsQuickSettings(_ source: WorkflowNode, entry: ModelCatalogEntry,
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

    /// nil means the target changed. An empty result keeps the new draft
    /// pending explicit choice. Only a single compatible copy gets a full check.
    public func verifiedQuickInstallations(for node: WorkflowNode,
        isCurrent: @MainActor () -> Bool) async -> [String: ModelID]? {
        guard let category = QuickCategory.category(for: node.operationID),
              let kind = WorkflowRegistry.standard.operation(node.operationID)?.definition.modelKind else { return [:] }
        return await verifiedQuickChoices(category: category, kind: kind, isCurrent: isCurrent) { _ in node }
    }

    /// Nil means the caller lost ownership. An empty result requires explicit selection.
    public func verifiedPictureInstallations(prompt: String,
        isCurrent: @MainActor () -> Bool) async -> [String: ModelID]? {
        await verifiedQuickChoices(category: .image, kind: .image, isCurrent: isCurrent) { entry in
            guard let op = entry.workflowProfileID, WorkflowModelRoutes.isImage(op),
                  let definition = WorkflowRegistry.standard.operation(op)?.definition,
                  definition.fields.contains(where: { $0.id == "promptText" }),
                  let identity = entry.workflowIdentity else { return nil }
            var fresh = definition.makeNode()
            WorkflowRegistry.standard.setInitialModel(identity, on: &fresh)
            fresh.parameters["promptText"] = .text(prompt)
            fresh.parameters["count"] = .integer(1)
            return fresh
        }
    }

    private func verifiedQuickChoices(category: QuickCategory, kind: WorkflowModelKind,
        isCurrent: @MainActor () -> Bool, proposed: (ModelCatalogEntry) -> WorkflowNode?) async -> [String: ModelID]? {
        guard let session, let owner = store, isCurrent() else { return nil }
        guard let library = modelLibrary else { return [:] }
        let generation = modelReadinessGeneration
        func current() -> Bool {
            !Task.isCancelled && isCurrent() && store === owner && !isChangingProject &&
                !closePending && generation == modelReadinessGeneration
        }
        let initial = await library.snapshot()
        guard current() else { return nil }
        var proposals: [String: WorkflowNode] = [:]
        let entries = initial.catalog.filter { entry in
            guard let id = entry.workflowIdentity, let node = proposed(entry),
                  supportsQuick(operationID: node.operationID, identity: id, category: category, conversation: false),
                  WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: id) else { return false }
            proposals[id] = node
            return true
        }
        let identities = Set(entries.compactMap(\.workflowIdentity))
        let catalogIDs = Set(entries.map(\.id))
        func relevant(_ snapshot: ModelLibrarySnapshot) -> Set<ModelID> {
            Set(snapshot.resources.compactMap { resource in
                let record = resource.record
                guard catalogIDs.contains(record.catalogID), record.registrationState == .registered,
                      record.state == .installed, resource.control.fileState == .verified else { return nil }
                return record.id
            })
        }
        let ids = relevant(initial)
        guard !ids.isEmpty else { return [:] }
        let preferences = identities.map { ($0, workflowInstallationID(for: $0)) }
        func refresh(_ snapshot: ModelLibrarySnapshot) -> Bool {
            guard current(), snapshot.revision >= modelAvailabilityRevision,
                  snapshot.connectedRootID == initial.connectedRootID, relevant(snapshot) == ids,
                  preferences.allSatisfy({ workflowInstallationID(for: $0.0) == $0.1 }) else { return false }
            observeModelAvailability(snapshot, demanded: [], deferringChecks: identities)
            return true
        }
        let checked = await library.checkAvailability(ids: ids)
        guard refresh(checked) else { return nil }
        // Include offline records here. If one reconnects during validation,
        // the final count must see it and require a choice.
        let compatible = Set(entries.compactMap { entry -> String? in
            guard let id = entry.workflowIdentity, let node = proposals[id], checked.records.contains(where: { $0.catalogID == entry.id && ids.contains($0.id) }),
                  supportsQuickSettings(node, entry: entry, kind: kind, session: session) else { return nil }
            return id
        })
        func unique(_ snapshot: ModelLibrarySnapshot) -> (String, ModelID)? {
            var result: (String, ModelID)?
            for id in compatible {
                let files = snapshot.runnableResources(identity: id)
                guard files.count <= 1 else { return nil }
                guard let file = files.first?.record.id, ids.contains(file), let node = proposals[id],
                      workflowSelection(operation: node.operationID, manual: id).blocker == nil,
                      workflowInstallationID(for: id).map({ $0 == file }) ?? true else { continue }
                guard result == nil else { return nil }
                result = (id, file)
            }
            return result
        }
        guard let (identity, file) = unique(checked) else { return [:] }
        let verified = await verifyPictureTarget(identity)
        guard current() else { return nil }
        let latest = await library.checkAvailability(ids: ids)
        guard refresh(latest), latest.uniqueRunnableResource(identity: identity)?.record.id == file else { return nil }
        guard verified, explicitModelReadiness[identity] == .available,
              let (confirmed, copy) = unique(latest), confirmed == identity, copy == file else { return [:] }
        return [identity: file]
    }

    /// A previous .available observation is not a result of this check.
    public func verifyPictureTarget(_ identity: String) async -> Bool {
        var verified = false
        await checkExplicitModelReadiness(for: [identity]) { verified = $0 == identity }
        return verified
    }

    private func checkExplicitModelReadiness(for identities: Set<String>?,
                                             onVerified: @MainActor (String) -> Void) async {
        guard let session, let capturedStore = store, !isChangingProject, !closePending else { return }
        let generation = modelReadinessGeneration
        var choices = explicitModelChoices.filter { identities?.contains($0.id) ?? true }
        if let identities {
            for identity in identities where !choices.contains(where: { $0.id == identity }) {
                guard let kind = WorkflowModelKind(rawValue: String(identity.prefix { $0 != ":" })) else { continue }
                choices.append(.init(id: identity, kind: kind, displayName: identity))
            }
        }
        for choice in choices {
            guard !Task.isCancelled, store === capturedStore, modelReadinessGeneration == generation else { return }
            guard WorkbenchModelAvailability.offers(configurationIdentity: choice.id) else {
                explicitModelReadiness[choice.id] = .unavailable
                modelIssue(WorkflowIssue("This model is unavailable.", code: "model.availability.notInThisVersion"), identity: choice.id)
                continue
            }
            let request = UUID()
            modelReadinessRequests[choice.id] = request
            // The library and bookmark checks below can suspend before the file stamps
            // are available. Only mark genuinely unresolved entries on this path.
            if (explicitModelReadiness[choice.id] ?? .unknown) == .unknown {
                explicitModelChecking.insert(choice.id)
            }
            defer {
                if modelReadinessRequests[choice.id] == request {
                    modelReadinessRequests[choice.id] = nil
                    explicitModelChecking.remove(choice.id)
                }
            }
            var rawNeedsPreparation = false
            var checkedInstallation: ModelID?
            var checkedBookmark: Data?
            do {
                let bookmarks = WorkflowModelBookmarks(settings: settings)
                let installation = try bookmarks.installation(for: choice.id)
                checkedInstallation = installation
                if installation == nil {
                    checkedBookmark = try bookmarks.entries().first {
                        $0.identity == choice.id && $0.kind == choice.kind
                    }?.bookmark
                }
                if let installation, let library = modelLibrary {
                    let snapshot = await library.checkAvailability(ids: [installation])
                    guard snapshot.revision >= modelAvailabilityRevision,
                          let record = snapshot.records.first(where: { $0.id == installation }) else {
                        throw WorkflowIssue("模型安装记录已改变或移除。", code: "state.failure.modelInstallationChangedOrRemoved")
                    }
                    guard record.registrationState == .registered else { throw WorkflowIssue("模型登记已解除，请在模型与下载中重新登记。", code: "state.failure.modelRegistrationRemoved") }
                    rawNeedsPreparation = record.state == .preparationRequired
                    let stamps = try WorkflowModelReadiness.stamps(for: record, in: snapshot)
                    let key = WorkflowModelReadiness.Key(library: ObjectIdentifier(library),
                                                         installation: installation, identity: choice.id)
                    let cached = WorkflowModelReadiness.hasSuccess(key, stamps: stamps)
                    guard modelReadinessRequests[choice.id] == request,
                          workflowBindingMatches(choice, installation: installation, bookmark: nil),
                          store === capturedStore, modelReadinessGeneration == generation, !isChangingProject,
                          !closePending else { return }
                    rememberModelAvailability(identity: choice.id, installation: installation, snapshot: snapshot)
                    if !cached || identities == nil {
                        explicitModelChecking.insert(choice.id)
                        explicitModelReadiness[choice.id] = .unknown
                        modelIssue(WorkflowIssue("正在核验模型文件与执行适配。", code: "state.model.checkingFiles"), identity: choice.id)
                    }
                    try await WorkflowModelReadiness.check(key, stamps: stamps, force: identities == nil) {
                        let binding = try await self.resolveWorkflowModel(choice.kind, identity: choice.id, session: session)
                        await binding.release()
                    }
                    let current = await library.checkAvailability(ids: [installation])
                    guard modelReadinessRequests[choice.id] == request,
                          workflowBindingMatches(choice, installation: installation, bookmark: nil) else { return }
                    guard current.revision >= modelAvailabilityRevision,
                          current.records.contains(where: { $0.id == installation && $0.state == .installed &&
                              $0.availability == .available }),
                          let currentRecord = current.records.first(where: { $0.id == installation }),
                          currentRecord.registrationState == .registered,
                          (try? WorkflowModelReadiness.stamps(for: currentRecord, in: current)) == stamps else {
                        WorkflowModelReadiness.invalidate(key, matching: stamps)
                        throw WorkflowIssue("核验期间模型文件或安装状态已改变。", code: "state.failure.modelFilesOrInstallationChangedDuringVerification")
                    }
                    modelAvailabilityRevision = max(modelAvailabilityRevision, current.revision)
                } else if let entry = try bookmarks.entries().first(where: {
                    $0.identity == choice.id && $0.kind == choice.kind
                }) {
                    let location = try await access.restore(entry.bookmark)
                    let stamps: [WorkflowModelReadiness.FileStamp]
                    do {
                        try await modelLibrary?.checkKnownResourceRegistration(.init(directory: location.url, revision: String(choice.id.dropFirst(choice.kind.rawValue.count + 1))))
                        stamps = try WorkflowModelReadiness.stamps(in: location.url)
                    }
                    catch { await access.release(location); throw error }
                    await access.release(location)
                    let key = WorkflowModelReadiness.Key(bookmark: entry.bookmark, identity: choice.id)
                    let cached = WorkflowModelReadiness.hasSuccess(key, stamps: stamps)
                    guard modelReadinessRequests[choice.id] == request,
                          workflowBindingMatches(choice, installation: nil, bookmark: entry.bookmark),
                          store === capturedStore, modelReadinessGeneration == generation, !isChangingProject,
                          !closePending else { return }
                    if !cached || identities == nil {
                        explicitModelChecking.insert(choice.id)
                        explicitModelReadiness[choice.id] = .unknown
                        modelIssue(WorkflowIssue("正在核验模型文件与执行适配。", code: "state.model.checkingFiles"), identity: choice.id)
                    }
                    try await WorkflowModelReadiness.check(key, stamps: stamps, force: identities == nil) {
                        let binding = try await self.resolveWorkflowModel(choice.kind, identity: choice.id, session: session)
                        await binding.release()
                    }
                    guard modelReadinessRequests[choice.id] == request else { return }
                    guard workflowBindingMatches(choice, installation: nil, bookmark: entry.bookmark) else {
                        WorkflowModelReadiness.invalidate(key, matching: stamps)
                        throw WorkflowIssue("核验期间模型授权已改变。", code: "state.failure.modelAccessChangedDuringVerification")
                    }
                    let current = try await access.restore(entry.bookmark)
                    let currentStamps: [WorkflowModelReadiness.FileStamp]
                    do {
                        try await modelLibrary?.checkKnownResourceRegistration(.init(directory: current.url, revision: String(choice.id.dropFirst(choice.kind.rawValue.count + 1))))
                        currentStamps = try WorkflowModelReadiness.stamps(in: current.url)
                    }
                    catch { await access.release(current); throw error }
                    await access.release(current)
                    guard currentStamps == stamps else {
                        WorkflowModelReadiness.invalidate(key, matching: stamps)
                        throw WorkflowIssue("核验期间模型文件已改变。", code: "state.failure.modelFilesChangedDuringVerification")
                    }
                } else if let library = modelLibrary, let resource = await library.snapshot().uniqueRunnableResource(identity: choice.id) {
                    let id = resource.record.id
                    let checked = await library.checkAvailability(ids: [id])
                    guard let record = checked.records.first(where: { $0.id == id }) else { throw WorkflowIssue("Model record changed.", code: "modelManagement.recordChanged") }
                    let stamps = try WorkflowModelReadiness.stamps(for: record, in: checked)
                    let key = WorkflowModelReadiness.Key(library: ObjectIdentifier(library), installation: id, identity: choice.id)
                    explicitModelChecking.insert(choice.id)
                    try await WorkflowModelReadiness.check(key, stamps: stamps, force: identities == nil) {
                        let binding = try await self.resolveInstalledWorkflowModel(id, kind: choice.kind, identity: choice.id, session: session, library: library)
                        await binding.release()
                    }
                    let latest = await library.checkAvailability(ids: [id])
                    guard latest.uniqueRunnableResource(identity: choice.id)?.record.id == id,
                          let current = latest.records.first(where: { $0.id == id }),
                          (try? WorkflowModelReadiness.stamps(for: current, in: latest)) == stamps else {
                        WorkflowModelReadiness.invalidate(key, matching: stamps)
                        throw WorkflowIssue("Model files changed during validation.", code: "modelManagement.recordChanged")
                    }
                } else {
                    guard modelReadinessRequests[choice.id] == request,
                          workflowBindingMatches(choice, installation: installation, bookmark: checkedBookmark) else { return }
                    explicitModelChecking.insert(choice.id)
                    explicitModelReadiness[choice.id] = .unknown
                    modelIssue(WorkflowIssue("正在核验模型文件与执行适配。", code: "state.model.checkingFiles"), identity: choice.id)
                    try await WorkflowModelReadiness.checkUncached {
                        let binding = try await self.resolveWorkflowModel(choice.kind, identity: choice.id, session: session)
                        await binding.release()
                    }
                }
                guard !Task.isCancelled, modelReadinessRequests[choice.id] == request,
                      workflowBindingMatches(choice, installation: checkedInstallation, bookmark: checkedBookmark),
                      store === capturedStore, modelReadinessGeneration == generation else { return }
                explicitModelReadiness[choice.id] = .available; modelIssue(nil, identity: choice.id)
                onVerified(choice.id)
            } catch is CancellationError { return
            } catch {
                guard !Task.isCancelled, modelReadinessRequests[choice.id] == request,
                      workflowBindingMatches(choice, installation: checkedInstallation, bookmark: checkedBookmark),
                      store === capturedStore, modelReadinessGeneration == generation else { return }
                explicitModelReadiness[choice.id] = rawNeedsPreparation ? .unprepared : .unavailable
                modelIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed"), identity: choice.id)
            }
        }
    }
    public func refreshWorkflowModels() {
        workflow?.textModelDescription = textModelStatus
        workflow?.imageModelDescription = modelStatus
        do { try rememberCurrentWorkflowModels() }
        catch {
            workflow?.reportIssue(WorkflowIssue("流程模型记录不可用。\n\(error.localizedDescription)",
                code: "state.context.workflowModelRecordsUnavailable", arguments: WorkflowIssue.causeArguments(for: error)))
            return
        }
        do {
            var choices: [WorkflowModelChoice] = try WorkflowModelBookmarks(settings: settings).entries().map {
                .init(id: $0.identity, kind: $0.kind, displayName: $0.name)
            }
            let catalog = try ModelCatalog.entries()
            for identity in try WorkflowModelBookmarks(settings: settings).installationIdentities() where !choices.contains(where: { $0.id == identity }) {
                guard let kind = WorkflowModelKind(rawValue: String(identity.prefix { $0 != ":" })),
                      let entry = catalog.first(where: { identity == kind.rawValue + ":" + $0.revision || identity == $0.workflowIdentity }) else { continue }
                choices.append(.init(id: identity, kind: kind, displayName: entry.title))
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
        } catch { workflow?.reportIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }

    public func publishTextToWorkflow(target suppliedTarget: WorkflowCanvasInsertionTarget? = nil,
                                      controller expectedController: WorkflowController? = nil) async {
        guard let text, let store, !isChangingProject, !closePending else { reportIssue(WorkflowIssue("请先在文字编辑器打开或创建文稿。", code: "state.notice.textEditorRequired")); return }
        // Capture both ends before suspension. A native action can supply the
        // scope it captured synchronously, before scheduling its Task.
        let document = text.editor.document
        let initialController = expectedController ?? workflow
        let initialTarget = suppliedTarget ?? initialController?.canvasInsertionTarget()
        if let initialController {
            guard workflow === initialController, initialController.services.store === store, initialTarget != nil else {
                reportIssue(WorkflowIssue("目标流程已改变或当前不可编辑，文稿未发布。", code: "state.notice.textPublishTargetChanged")); return
            }
        }
        await openWorkflow()
        guard self.store === store, let controller = workflow, controller.services.store === store,
              !isChangingProject, !closePending,
              initialController == nil || initialController === controller,
              let target = initialTarget ?? controller.canvasInsertionTarget() else { return }
        await controller.publishText(document.text, origin: "text-document:" + document.id.uuidString + ":" + document.revision.uuidString,
                                     target: target)
    }

    public func returnWorkflowText(_ reference: WorkflowAssetReference) async {
        guard !isBusy, !isChangingProject, !closePending, let store, reference.kind == .text else { return }
        do {
            let data = try await store.workflowData(reference)
            guard let value = String(data: data, encoding: .utf8) else { throw WorkflowIssue("资产不是 UTF-8 文字。", code: "state.failure.assetNotUTF8Text") }
            guard self.store === store, !isChangingProject, !closePending else { throw WorkflowIssue("项目已切换；未向另一项目创建文稿。", code: "state.failure.projectChangedDocumentNotCreated") }
            // Explicitly create a fresh editable draft; never replace the currently open user's text.
            let previousDocumentID = text?.editor.document.id
            await createTextDocument(name: creationText("project.creation.workflowDocument", "Document from Workflow"))
            guard self.store === store, let text, text.editor.document.id != previousDocumentID else {
                throw WorkflowIssue("未能创建新文稿；未替换当前文稿。", code: "state.failure.newDocumentCreationFailed")
            }
            editText(value, documentID: text.editor.document.id)
            try await flushDraft(to: store)
        } catch { report(error, context: "流程文字未能返回文稿，原件保留", contextCode: "state.context.workflowTextReturnFailed") }
    }

    private func installAudioController(for audioStore: ProjectStore) {
        audio?.deactivateAfterClose()
        guard audioEnabled, let manifest else { audio = nil; return }
        let contextID = UUID()
        let transport = injectedAudioTransport ?? AudioTransport(recordingEnabled: audioRecordingEnabled)
        audio = ProjectAudioController(contextID: contextID, store: audioStore,
                                       transport: transport,
                                       recordingEnabled: audioRecordingEnabled) { [weak self] updated in
            guard let self, self.audio?.contextID == contextID else { return }
            let previousDocumentID = self.activeDocumentID
            self.applyManifest(updated)
            if previousDocumentID != self.activeDocumentID { self.loadActiveDocument() }
        }
        audio?.synchronize(manifest)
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
                        let id = try await modelLibrary.registerExisting(at: previous.url)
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
                let id = try await modelLibrary.registerExisting(at: url)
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
        else { reportIssue(WorkflowIssue("Seed 必须是 0 到 18446744073709551615 之间的整数。", code: "state.notice.seedOutOfRange")); return }
        let id = UUID()
        let input: ImageRequest
        do { input = try imageSettings.request(prompt: prompt, seed: seed, capability: imageCapability) }
        catch { report(error, context: "生成配置暂不可执行；输入已保留", contextCode: "state.context.generationConfigurationUnavailable"); return }
        let referenceID = referenceImageAssetID
        let savedDraft = queueDraftWrite(draft, documentID: documentID, store: store)
        draftWriter?.cancel()
        let selectedID = selectedModelID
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
                let request = InferenceRequest(id: id, model: reference, input: .image(frozenInput),
                    loadingSelection: frozenInput.loadingStrategy == .ssdLayered ? nil : .automatic)
                await admit(request, documentID: documentID, savedDraft: savedDraft, store: store, session: session,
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

    private func admit(_ request: InferenceRequest, documentID: UUID,
                       savedDraft: Task<ProjectManifest, Error>, store: ProjectStore, session: WorkbenchSession,
                       backendID: String? = nil, imageReferenceAssetID: UUID? = nil) async {
        do {
            let saved = try await savedDraft.value
            applyManifest(saved)
            let capturedVideo: ProjectDocument?
            if case .video = request.input { capturedVideo = saved.documents.first { $0.id == documentID } }
            else { capturedVideo = nil }
            applyManifest(try await store.enqueue(request: request, documentID: documentID,
                                                 capturedVideoDocument: capturedVideo,
                                                 capturedImageReferenceAssetID: imageReferenceAssetID))
            if cancellationRequests.contains(request.id) {
                await finish(id: request.id, outcome: .cancelled, store: store)
                return
            }
            await drainVideoPreview()
            if cancellationRequests.contains(request.id) {
                await finish(id: request.id, outcome: .cancelled, store: store)
                return
            }
            let run = try await session.engine.submit(request, backendID: backendID ?? session.backendID)
            handles[run.id] = run
            phases[run.id] = cancellationRequests.contains(run.id) ? "正在取消" : "排队中"
            phaseCodes[run.id] = cancellationRequests.contains(run.id) ? "cancelling" : "queued"
            // This task belongs to the workbench, not to a SwiftUI view's lifetime.
            workers[run.id] = Task { [self] in
                do {
                    for try await event in run.events {
                        if case .progress(let completed, let total) = event, total > 0 {
                            progress[run.id] = min(1, max(0, Double(completed) / Double(total)))
                        }
                    }
                } catch {
                    // The authoritative outcome follows release, even after stream failure.
                }
                let outcome = await run.outcome()
                await finish(id: run.id, outcome: outcome, store: store)
            }
            if cancellationRequests.contains(run.id) { await run.cancel() }
        } catch {
            if error is CancellationError, cancellationRequests.contains(request.id),
               (await store.snapshot()).jobs.contains(where: { $0.id == request.id }) {
                await finish(id: request.id, outcome: .cancelled, store: store)
                return
            }
            let failure = (error as? InferenceFailure) ?? .backendFailed(error.localizedDescription)
            if (await store.snapshot()).jobs.contains(where: { $0.id == request.id }) {
                await finish(id: request.id, outcome: .failed(failure), store: store)
            } else {
                await removeActive(request.id)
                phases.removeValue(forKey: request.id); phaseCodes.removeValue(forKey: request.id)
                liveStates.removeValue(forKey: request.id)
                report(error, context: "任务未能保存，因此没有开始生成", contextCode: "state.context.jobSavePreventedGeneration")
            }
        }
    }

    public func cancel(_ id: UUID) async {
        guard activeJobIDs.contains(id) else { return }
        cancellationRequests.insert(id)
        imageAdmissions[id]?.cancel()
        audioAdmissions[id]?.cancel()
        videoAdmissions[id]?.cancel()
        pitchAdmissions[id]?.cancel()
        liveStates[id] = .cancelling
        phases[id] = "正在取消，等待计算结束并释放资源"; phaseCodes[id] = "cancellingDrain"
        if let run = handles[id] { await run.cancel() }
    }

    private func finish(id: UUID, outcome: RunOutcome, store: ProjectStore) async {
        liveStates[id] = .saving
        phases[id] = "正在保存作品与记录"; phaseCodes[id] = "saving"
        do {
            try await persist(id: id, outcome: outcome, store: store)
            pendingSaves.removeValue(forKey: id)
        } catch {
            pendingSaves[id] = outcome
            phases[id] = "保存未完成，请连接磁盘后重试恢复"; phaseCodes[id] = "saveRecovery"
            report(error, context: "计算已结束，但记录尚未保存。作品文件会保留；请使用“恢复作品”重试", contextCode: "state.context.computationFinishedSavePending")
        }
        await removeActive(id)
        if pendingSaves[id] == nil { phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id); liveStates.removeValue(forKey: id) }
        await refreshAssets()
        await refreshPitchAnalysis()
    }

    private func persist(id: UUID, outcome: RunOutcome, store: ProjectStore) async throws {
        switch outcome {
        case .completed(let result):
            let origin = manifest?.jobs.first(where: { $0.id == id })?.documentID
            let selection = selectionVersion
            let localResult: InferenceResult
            if let owner = session?.artifactStore, owner !== store,
               let request = manifest?.jobs.first(where: { $0.id == id })?.request {
                localResult = try await store.copyRuntimeResult(result, request: request, from: owner)
            } else { localResult = result }
            applyManifest(try await store.complete(id: id, result: localResult, names: creationNames))
            if automaticResultSelectionEnabled, activeDocument?.kind == .image, !showingAllArtworks, origin == activeDocumentID, selection == selectionVersion,
               let assetID = manifest?.jobs.first(where: { $0.id == id })?.artifactIDs.first {
                await selectAsset(assetID)
            }
        case .cancelled:
            applyManifest(try await store.updateJob(id: id, state: .cancelled))
        case .failed(let failure):
            let presentation = WorkflowIssue.presentation(for: failure)
            applyManifest(try await store.updateJob(id: id, state: .failed, error: failure.localizedDescription,
                errorCode: presentation?.code, errorArguments: presentation?.arguments))
            report(failure, context: "生成失败", contextCode: "state.context.generationFailed")
        }
    }

    private func removeActive(_ id: UUID) async {
        // The authoritative run outcome has drained and released compute before this point.
        // Hold the library lease through cancellation, then release before declaring the job idle.
        if let lease = usageLeases.removeValue(forKey: id), let modelLibrary {
            await modelLibrary.release(lease)
        }
        if let binding = pitchRunBindings.removeValue(forKey: id) { await binding.release() }
        activeJobIDs.remove(id)
        handles.removeValue(forKey: id)
        workers.removeValue(forKey: id)
        cancellationRequests.remove(id)
        if activeJobIDs.isEmpty { poller?.cancel(); poller = nil }
    }

    private func startPolling() {
        guard poller == nil, let session else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                let snapshot = await session.status()
                guard let self, !Task.isCancelled else { return }
                for id in snapshot.queuedRunIDs where self.activeJobIDs.contains(id)
                    && !self.cancellationRequests.contains(id) && self.liveStates[id] != .saving {
                    self.phases[id] = "排队中"
                    self.phaseCodes[id] = "queued"
                    self.liveStates[id] = .queued
                }
                if let id = snapshot.activeRunID, self.activeJobIDs.contains(id), self.liveStates[id] != .saving {
                    self.phases[id] = self.cancellationRequests.contains(id)
                        ? "正在取消，等待计算结束并释放资源" : (snapshot.phase ?? "正在生成")
                    self.phaseCodes[id] = self.cancellationRequests.contains(id) ? "cancellingDrain" : snapshot.phaseCode(for: id)
                    self.liveStates[id] = self.cancellationRequests.contains(id) ? .cancelling : (snapshot.state ?? .generating)
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    public func recoverArtifacts() async {
        guard let store, !isBusy, !isChangingProject else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        await recoverArtifacts(in: store)
    }

    private func recoverArtifacts(in store: ProjectStore) async {
        do {
            try await flushDraft(to: store)
            for (id, outcome) in pendingSaves {
                try await persist(id: id, outcome: outcome, store: store)
                pendingSaves.removeValue(forKey: id)
                phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id)
                liveStates.removeValue(forKey: id)
            }
            if let owner = session?.artifactStore, owner !== store {
                applyManifest(try await store.recoverSharedRuntimeArtifacts(from: owner, names: creationNames))
            } else { applyManifest(try await store.recoverPublishedArtifacts(names: creationNames)) }
            await refreshAssets()
        } catch { report(error, context: "恢复尚未完成，请确认项目磁盘可用且允许写入", contextCode: "state.context.recoveryIncomplete") }
    }

    /// Compatibility entry point: reuse always creates a separate creative document.
    public func copySettings(from jobID: UUID) async {
        guard let assetID = manifest?.jobs.first(where: { $0.id == jobID })?.artifactIDs.first else { return }
        await forkDocument(from: assetID)
    }

    public func createDocument(name: String = "新创作") async {
        guard navigationReady() else { return }
        guard let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createDocument(name: name))
            showingAllArtworks = false
            loadActiveDocument()
        } catch { audio?.resumeAdmissions(); report(error, context: "无法新建创作；当前输入已保留", contextCode: "state.context.newCreationFailed") }
    }

    /// Imports into project ownership and switches only after all current editor state is safe.
    public func importImageReference(at url: URL, name: String, documentID originID: UUID,
                                     navigationEpoch originEpoch: UInt64) async {
        guard navigationReady(), let store, let documentID = activeDocumentID,
              creatorMode == .image, documentID == originID, navigationEpoch == originEpoch,
              activeDocument?.kind == .image, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        let selection = selectionVersion
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try await flushDraft(to: store)
            let updated = try await store.importImageReference(at: url, name: name, documentID: documentID)
            guard self.store === store, activeDocumentID == documentID else { return }
            applyManifest(updated)
            if selection == selectionVersion {
                selectedAssetID = updated.documents.first { $0.id == documentID }?.selectedAssetID
                selectionVersion &+= 1
            }
            referenceImageAssetID = updated.documents.first { $0.id == documentID }?.draft.referenceImageAssetID
            try await flushDraft(to: store)
            await refreshAssets()
        } catch { report(error, context: "参考图导入失败；原文件和当前输入已保留", contextCode: "state.context.referenceImportFailed") }
    }

    public func setImageReference(_ assetID: UUID?, documentID originID: UUID,
                                 navigationEpoch originEpoch: UInt64) async {
        guard let store, let documentID = activeDocumentID, activeDocument?.kind == .image,
              creatorMode == .image, documentID == originID, navigationEpoch == originEpoch,
              !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        let selection = selectionVersion
        do {
            try await flushDraft(to: store)
            let updated = try await store.setImageReference(assetID, documentID: documentID)
            guard self.store === store, activeDocumentID == documentID else { return }
            applyManifest(updated)
            if selection == selectionVersion {
                selectedAssetID = updated.documents.first { $0.id == documentID }?.selectedAssetID
                selectionVersion &+= 1
            }
            referenceImageAssetID = assetID
            try await flushDraft(to: store)
        } catch { report(error, context: "无法更换参考图；已有内容保留", contextCode: "state.context.referenceReplacementFailed") }
    }

    public func importAudio(at url: URL, name: String) async -> Bool {
        guard navigationReady(), let store, let audio, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            let contextID = audio.contextID
            let updated = try await store.importAudio(at: url, name: name)
            guard self.store === store, self.audio?.contextID == contextID else {
                audio.resumeAdmissions(); return false
            }
            applyManifest(updated)
            showingAllArtworks = false
            loadActiveDocument()
            guard let documentID = activeDocumentID else { return false }
            return await audio.refreshInspection(contextID: contextID, documentID: documentID)
        } catch {
            audio.resumeAdmissions()
            report(error, context: "原声导入失败；来源和当前文档均已保留", contextCode: "state.context.originalAudioImportFailed")
            return false
        }
    }

    public func startAudioRecording(name: String) async -> Bool {
        guard workflowCapture == nil, chatCapture == nil else { return false }
        guard audioRecordingEnabled else {
            reportIssue(WorkflowIssue("无法开始录音。\n当前项目会话未启用录音能力。", code: "state.notice.recordingUnavailable"))
            return false
        }
        guard navigationReady(), let store, let audio, !isChangingProject, !closePending else { return false }
        do { try await flushDraft(to: store) }
        catch { report(error, context: "当前文档尚未安全保存，不能开始录音", contextCode: "state.context.recordingBlockedBySave"); return false }
        let result = await audio.startRecording(name: name)
        if !result, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
        return result
    }

    public func startChatRecording(sessionID: UUID, controller: ChatController, locale: String, recordingName: String = "Chat voice recording", transcriptName: String = "Speech transcription", draftName: String = "Transcription draft") async {
        guard chat === controller, !isBusy, !isChangingProject, !closePending, audioRecordingEnabled,
              let store, let audio, workflowCapture == nil, chatCapture == nil else { return }
        let id = UUID()
        chatCapture = (id, controller, store, audio, nil, locale, transcriptName, draftName); chatRecordingSessionID = sessionID
        do {
            try await flushDraft(to: store)
            await drainVideoPreview(); audioCreationTransport.stopPlayback()
            guard chat === controller, self.store === store, chatCapture?.id == id else { return }
            let identity = await audio.startRecordingWithIdentity(name: recordingName)
            guard chatCapture?.id == id else { return }
            guard let identity else { throw WorkflowIssue(audio.errorMessage ?? "录音未开始。", code: audio.errorCode ?? "project.failure.recordingNotStarted", arguments: audio.errorArguments) }
            chatCapture?.identity = identity
        } catch {
            if chatCapture?.id == id { chatCapture = nil; chatRecordingSessionID = nil }
            report(error, context: "聊天录音未开始", contextCode: "state.context.chatRecordingNotStarted")
        }
    }
    public func finishChatRecording() async {
        guard let capture = chatCapture, let owner = chatRecordingSessionID else { return }
        var recordingSaved = false
        do {
            guard let identity = capture.identity else {
                _ = await capture.audio.finishRecording()
                if chatCapture?.id == capture.id { chatCapture = nil; chatRecordingSessionID = nil }
                return
            }
            let assetID = try await capture.audio.finishRecordingAsset(identity)
            recordingSaved = true
            guard chatCapture?.id == capture.id else { return }
            chatCapture = nil; chatRecordingSessionID = nil
            guard chat === capture.chat, store === capture.store else { return }
            let reference = try await capture.store.pinWorkflowAsset(assetID)
            try await capture.chat.transcribeSpeech(reference, sessionID: owner, locale: capture.locale, transcriptName: capture.transcriptName, draftName: capture.draftName)
        } catch {
            report(error, context: recordingSaved ? "原录音已保留；聊天转写未完成" : "录音尚未完成保存",
                code: recordingSaved ? "chat.recording.transcriptionIncomplete" : "chat.recording.saveIncomplete")
        }
    }

    public func startWorkflowRecording(nodeID: UUID, controller: WorkflowController) async {
        guard workflow === controller else { return }
        guard navigationReady() else {
            if let errorMessage { controller.reportIssue(.init(errorMessage, code: errorCode, arguments: errorArguments)) }
            return
        }
        guard workflow === controller, workflowCapture == nil, chatCapture == nil, !controller.isRunning,
              audioRecordingEnabled, let store, let audio,
              let target = controller.assetBindingTarget(nodeID: nodeID), !audio.isBusy, !isChangingProject, !closePending else { return }
        let id = UUID()
        workflowCapture = (id, controller, target, audio, false, nil); workflowRecordingNodeID = nodeID
        do {
            try await flushDraft(to: store)
            await drainVideoPreview(); audioCreationTransport.stopPlayback()
            guard workflow === controller, self.store === store, controller.isCurrent(target), workflowCapture?.id == id,
                  !audio.isBusy, !isChangingProject, !closePending else {
                throw AudioMediaError.unavailable("录音开始前项目或输入已改变", presentationCode: "media.audio.unavailable.recordingInputChanged")
            }
            workflowCapture?.admitted = true
            let identity = await audio.startRecordingWithIdentity(name: creationText("project.creation.workflowRecording", "Workflow Recording"))
            guard workflowCapture?.id == id else { return }
            guard let identity else { throw AudioMediaError.unavailable(audio.errorMessage ?? "未开始录音", presentationCode: audio.errorCode ?? "media.audio.recordingNotStarted", arguments: audio.errorArguments) }
            workflowCapture?.identity = identity
        } catch {
            if workflowCapture?.id == id { workflowCapture = nil; workflowRecordingNodeID = nil }
            controller.reportIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed"))
        }
    }

    public func finishWorkflowRecording() async {
        guard let capture = workflowCapture else { return }
        do {
            if let identity = capture.identity {
                let assetID = try await capture.audio.finishRecordingAsset(identity)
                guard workflowCapture?.id == capture.id else { return }
                workflowCapture = nil; workflowRecordingNodeID = nil
                guard workflow === capture.controller else { return }
                await capture.controller.bindRecordedAsset(assetID, target: capture.target)
            } else {
                // Explicitly cancel a permission wait, without adopting an old recording.
                if capture.admitted { _ = await capture.audio.finishRecording() }
                if workflowCapture?.id == capture.id { workflowCapture = nil; workflowRecordingNodeID = nil }
            }
        } catch { capture.controller.reportIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }

    public func prepareWorkflowPreview(_ reference: WorkflowAssetReference, controller: WorkflowController, requestID: UUID) async -> URL? {
        guard workflow === controller, !isBusy, !isChangingProject, !closePending, let store else { return nil }
        workflowPreviewReference = reference
        workflowPreviewRequestID = requestID
        do {
            let (url, asset) = try await store.workflowMedia(reference)
            try Task.checkCancellation()
            guard workflow === controller, self.store === store, workflowPreviewRequestID == requestID,
                  workflowPreviewReference == reference, !isBusy, !isChangingProject, !closePending else { return nil }
            await drainVideoPreview()
            try Task.checkCancellation()
            guard workflow === controller, self.store === store, workflowPreviewReference == reference,
                  workflowPreviewRequestID == requestID,
                  !isBusy, !isChangingProject, !closePending else { return nil }
            audio?.transport.stopPlayback(); audioCreationTransport.stopPlayback()
            if reference.kind == .audio {
                guard let metadata = asset.metadata.audio else { throw AudioMediaError.invalidMedia("缺少已登记音频格式", presentationCode: "media.audio.invalidMedia.registeredAudioFormatMissing") }
                let policy = try await store.workflowAudioPlaybackPolicy(reference)
                try Task.checkCancellation()
                guard workflow === controller, self.store === store, workflowPreviewRequestID == requestID,
                      workflowPreviewReference == reference, !isBusy, !isChangingProject, !closePending else { return nil }
                try audioCreationTransport.preparePlayback(url: url, format: metadata.format, policy: policy)
            } else if reference.kind == .video {
                guard asset.metadata.video != nil else { throw AudioMediaError.invalidMedia("缺少已登记视频格式", presentationCode: "media.audio.invalidMedia.registeredVideoFormatMissing") }
                videoPreviewURL = url
            } else { throw AudioMediaError.unavailable("此资产不是音视频", presentationCode: "media.audio.unavailable.assetIsNotAudiovisual") }
            return url
        } catch { if workflowPreviewRequestID == requestID, !(error is CancellationError) { controller.reportIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }; return nil }
    }

    public func playWorkflowAudio(_ reference: WorkflowAssetReference, requestID: UUID) {
        guard workflowPreviewRequestID == requestID, workflowPreviewReference == reference, reference.kind == .audio, !isBusy else { return }
        do { try audioCreationTransport.play() } catch { workflow?.reportIssue(WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func pauseWorkflowAudio(_ reference: WorkflowAssetReference, requestID: UUID) {
        guard workflowPreviewRequestID == requestID, workflowPreviewReference == reference,
              reference.kind == .audio else { return }
        audioCreationTransport.pause()
    }
    public func endWorkflowPreview(_ reference: WorkflowAssetReference, requestID: UUID) {
        guard workflowPreviewRequestID == requestID, workflowPreviewReference == reference else { return }
        workflowPreviewRequestID = nil; workflowPreviewReference = nil; audioCreationTransport.stopPlayback(); stopVideoPreview()
    }

    public func finishAudioRecording() async -> Bool {
        guard let audio, !isChangingProject, !closePending else { return false }
        let result = await audio.finishRecording()
        if !result, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
        return result
    }

    public func retryPendingAudioCapture(id: UUID) async -> Bool {
        guard !isTextWorking, !isRegisteringTextModel, text?.hasPendingCandidate != true,
              let store, let audio, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        guard await audio.prepareForRecovery(id: id) else {
            if let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
            return false
        }
        do { try await flushDraft(to: store) }
        catch {
            audio.resumeAdmissions()
            report(error, context: "当前文档尚未安全保存，不能恢复录音", contextCode: "state.context.recordingRecoveryBlockedBySave")
            return false
        }
        let result = await audio.retryPendingCapture(id: id)
        if !result {
            audio.resumeAdmissions()
            if let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
        }
        return result
    }

    @discardableResult
    public func keepPendingAudioCaptureForRecovery(id: UUID) -> Bool {
        guard !isChangingProject, !closePending, let audio,
              audio.keepPendingCaptureForRecovery(id: id) else { return false }
        if let capture = workflowCapture, capture.audio === audio,
           capture.identity?.contextID == audio.contextID, capture.identity?.captureID == id {
            workflowCapture = nil; workflowRecordingNodeID = nil
        }
        return true
    }

    @discardableResult
    public func setAudioNoteInput(_ value: String, contextID: UUID, documentID: UUID) -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return audio?.setNoteInput(value, contextID: contextID, documentID: documentID) ?? false
    }

    @discardableResult
    public func setAudioClipInput(name: String, range: AudioFrameRange?, note: String = "",
                                  contextID: UUID, documentID: UUID) -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return audio?.setClipInput(name: name, range: range, note: note,
                                   contextID: contextID, documentID: documentID) ?? false
    }

    @discardableResult
    public func discardAudioEditorInput(contextID: UUID, documentID: UUID) -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return audio?.discardUnsubmittedInput(contextID: contextID, documentID: documentID) ?? false
    }

    public func saveAudioNote(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.saveNote(contextID: contextID, documentID: documentID) ?? false
    }

    public func addAudioClip(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.addClip(contextID: contextID, documentID: documentID) ?? false
    }

    public func selectFullAudio(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.selectFullAudio(contextID: contextID, documentID: documentID) ?? false
    }

    public func selectAudioClip(id: UUID, contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.selectClip(id: id, contextID: contextID, documentID: documentID) ?? false
    }

    public func refreshActiveAudioInspection(contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.refreshInspection(contextID: contextID, documentID: documentID) ?? false
    }

    public func exportOriginalAudio(to url: URL, contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.exportOriginal(to: url, contextID: contextID, documentID: documentID) ?? false
    }

    public func exportAudioClip(id: UUID, to url: URL,
                                contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.exportClip(id: id, to: url, contextID: contextID, documentID: documentID) ?? false
    }

    public func exportAudioRange(_ range: AudioFrameRange, to url: URL,
                                 contextID: UUID, documentID: UUID) async -> Bool {
        guard !isChangingProject, !closePending else { return false }
        return await audio?.exportRange(range, to: url, contextID: contextID,
                                        documentID: documentID) ?? false
    }

    public func prepareRecipePNG(assetID: UUID, disclosure: RecipeDisclosure) async throws -> Data {
        guard let store, !isChangingProject, !closePending else { throw ProjectStoreError.invalidTransition }
        return try await store.prepareRecipePNG(assetID: assetID, disclosure: disclosure)
    }

    public func createRecipeDocument(_ recipe: GenerationRecipe, expectedProjectID: UUID) async -> Bool {
        guard navigationReady() else { return false }
        guard let store, manifest?.id == expectedProjectID, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createRecipeDocument(recipe, name: creationText("project.creation.fromRecipe", "From PNG Recipe")))
            showingAllArtworks = false
            loadActiveDocument()
            return true
        } catch { audio?.resumeAdmissions(); report(error, context: "无法从配方新建创作；当前输入已保留", contextCode: "state.context.recipeCreationFailed"); return false }
    }

    public func renameDocument(id: UUID, name: String) async {
        guard let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do { applyManifest(try await store.renameDocument(id: id, name: name)) }
        catch { report(error, context: "创作名称未能保存", contextCode: "state.context.creationNameSaveFailed") }
    }

    @discardableResult public func selectDocument(id: UUID) async -> Bool {
        guard navigationReady(), let target = documents.first(where: { $0.id == id }),
              availableCreatorModes.contains(CreatorMode(target.kind)),
              let store, !isChangingProject, !closePending else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.selectDocument(id: id))
            showingAllArtworks = false
            loadActiveDocument()
            return true
        } catch { audio?.resumeAdmissions(); report(error, context: "草稿未能安全保存，仍留在当前创作", contextCode: "state.context.draftSaveCreationRetained"); return false }
    }

    public func showAllArtworks() async {
        guard navigationReady() else { return }
        guard let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            showingAllArtworks = true
            selectionVersion &+= 1
            audio?.resumeAdmissions()
        } catch { audio?.resumeAdmissions(); report(error, context: "草稿未能安全保存，仍留在当前创作", contextCode: "state.context.draftSaveCreationRetained") }
    }

    public func selectAsset(_ id: UUID?) async {
        guard let store, !isChangingProject, !closePending else { return }
        if let id, !visibleAssets.contains(where: { $0.id == id }) { return }
        selectionVersion &+= 1
        let version = selectionVersion
        if showingAllArtworks { selectedAssetID = id; return }
        guard let documentID = activeDocumentID else { return }
        let preceding = selectionWriteTail
        let write = Task {
            if let preceding { await preceding.value }
            return try await store.setSelectedAsset(id, documentID: documentID)
        }
        selectionWriteTail = Task { _ = try? await write.value }
        do {
            let updated = try await write.value
            guard self.store === store else { return }
            applyManifest(updated)
            if activeDocumentID == documentID, !showingAllArtworks, version == selectionVersion {
                selectedAssetID = id
            }
        } catch { report(error, context: "作品选择未能保存", contextCode: "state.context.resultSelectionSaveFailed") }
    }

    private func queueMetadataWrite(
        _ operation: @escaping @Sendable () async throws -> ProjectManifest
    ) -> Task<ProjectManifest, Error> {
        let preceding = metadataWriteTail
        let write = Task {
            if let preceding { await preceding.value }
            return try await operation()
        }
        metadataWriteTail = Task { _ = try? await write.value }
        return write
    }

    public var canEditLibraryMetadata: Bool { store != nil && !isChangingProject && !closePending }

    /// Captures the actual writer and per-field baseline; unrelated annotation edits survive.
    public func saveAssetAnnotations(owner: ProjectStore, expected: ProjectAssetEditBaseline,
                                     name: String? = nil, note: String? = nil, isFavorite: Bool? = nil) async throws {
        guard canEditLibraryMetadata, store === owner, manifest?.id == expected.projectID,
              manifest?.effectiveInstanceID == expected.instanceID else { throw WorkflowIssue("作品所属实例已改变，草稿未提交。", code: "state.failure.assetInstanceChangedDraftNotSubmitted") }
        let write = queueMetadataWrite { [weak self] in
            guard await MainActor.run(body: { self?.store === owner && self?.manifest?.effectiveInstanceID == expected.instanceID }) else {
                throw WorkflowIssue("作品所属实例已改变，草稿未提交。", code: "state.failure.assetInstanceChangedDraftNotSubmitted")
            }
            return try await owner.updateAsset(id: expected.assetID, name: name, note: note, isFavorite: isFavorite, expected: expected)
        }
        let updated = try await write.value
        guard store === owner, manifest?.effectiveInstanceID == expected.instanceID else {
            throw WorkflowIssue("注释已写入原实例；当前实例已改变，请重新查看原作品。", code: "state.failure.annotationsSavedToOriginalInstance")
        }
        applyManifest(updated)
        await workflow?.refreshAvailableAssets(instanceID: expected.instanceID)
    }

    public func updateCandidate(assetID: UUID, name: String? = nil, isFavorite: Bool? = nil, note: String? = nil) async {
        guard let owner = store, let manifest, let asset = manifest.assets.first(where: { $0.id == assetID }), canEditLibraryMetadata else { return }
        do { try await saveAssetAnnotations(owner: owner, expected: .init(project: manifest, asset: asset), name: name, note: note, isFavorite: isFavorite) }
        catch { if store === owner { report(error, context: "作品名称、收藏或备注未能保存", contextCode: "state.context.resultMetadataSaveFailed") } }
    }

    public func adoptAsset(id: UUID) async {
        guard let store, !isChangingProject, !closePending,
              let asset = manifest?.assets.first(where: { $0.id == id }),
              let owner = manifest?.jobs.first(where: { $0.id == asset.jobID })?.documentID else { return }
        let write = queueMetadataWrite { try await store.adoptAsset(id: id, documentID: owner) }
        do { applyManifest(try await write.value) }
        catch { report(error, context: "采用状态未能保存", contextCode: "state.context.adoptionSaveFailed") }
    }

    public func clearAdoptedAsset(documentID: UUID) async {
        guard let store, !isChangingProject, !closePending else { return }
        let write = queueMetadataWrite { try await store.adoptAsset(id: nil, documentID: documentID) }
        do { applyManifest(try await write.value) }
        catch { report(error, context: "取消采用未能保存", contextCode: "state.context.revokeAdoptionSaveFailed") }
    }

    public func forkCompatibilityWarning(for assetID: UUID) -> String? {
        forkCompatibilityIssue(for: assetID)?.reason
    }

    public func forkCompatibilityIssue(for assetID: UUID) -> WorkflowIssue? {
        guard let asset = manifest?.assets.first(where: { $0.id == assetID }),
              let job = manifest?.jobs.first(where: { $0.id == asset.jobID }),
              case .image(let image) = job.request.input else {
            return WorkflowIssue("此作品缺少可复用的图像生成条件。", code: "workbench.native.fork.missing")
        }
        guard (try? imageCapability.validate(image)) != nil,
              let revision = job.request.model.revision, revision == selectedModelRevision else {
            return WorkflowIssue("原作品的模型版本或参数与当前模型不同，或无法确认。继续将保留提示词、Seed和尺寸条件；不兼容项需要明确调整，不能保证得到相同图片。", code: "workbench.native.fork.mismatch")
        }
        return nil
    }

    public func forkDocument(from assetID: UUID, acknowledgeCurrentModel: Bool = false, name: String = "从作品继续") async {
        guard navigationReady() else { return }
        guard let store, !isChangingProject, !closePending,
              let asset = manifest?.assets.first(where: { $0.id == assetID }),
              let job = manifest?.jobs.first(where: { $0.id == asset.jobID }),
              case .image(let image) = job.request.input else { return }
        guard image.steps == imageCapability.steps, image.guidanceScale == imageCapability.guidanceScale else {
            reportIssue(WorkflowIssue("原作品使用 \(image.steps) 步、guidance \(image.guidanceScale)，当前实现使用 \(imageCapability.steps) 步、guidance \(imageCapability.guidanceScale)。暂不能直接复用这组条件；原作品保持不变。", code: "state.notice.recipeStepsMismatch", arguments: ["steps": String(image.steps), "guidance": String(image.guidanceScale), "currentSteps": String(imageCapability.steps), "currentGuidance": String(imageCapability.guidanceScale)]))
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

    public func canCancel(_ id: UUID) -> Bool {
        activeJobIDs.contains(id) && !cancellationRequests.contains(id)
        && liveStates[id] != .saving && liveStates[id] != .releasing
    }

    /// A reusable application operation; the caller chooses a destination and grants access.
    public func export(assetID: UUID, to url: URL) async {
        guard let store, !isChangingProject else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do { try await store.export(assetID: assetID, to: url) }
        catch { report(error, context: "导出失败；请使用新文件名并检查目标磁盘", contextCode: "state.context.exportFailed") }
    }

    private func refreshAssets() async {
        guard let store, let manifest else { return }
        var urls: [UUID: URL] = [:]
        var firstFailure: Error?
        for asset in manifest.assets {
            do { urls[asset.id] = try await store.assetURL(for: asset) }
            catch is CancellationError { return }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        guard !Task.isCancelled else { return }
        guard self.store === store, self.manifest?.effectiveInstanceID == manifest.effectiveInstanceID,
              self.manifest?.revision == manifest.revision,
              self.manifest?.assets == manifest.assets else { return }
        assetURLs = urls
        if let firstFailure { report(firstFailure, context: "部分作品暂时无法读取，请检查项目所在磁盘", contextCode: "state.context.someResultsUnavailable") }
    }

    /// Accept only the current instance and a nonstale revision after actor suspension.
    static func acceptsManifest(_ updated: ProjectManifest, current: ProjectManifest?) -> Bool {
        guard let current else { return false }
        return current.id == updated.id &&
            current.effectiveInstanceID == updated.effectiveInstanceID &&
            updated.revision >= current.revision
    }

    private func applyManifest(_ updated: ProjectManifest) {
        // Actor calls can resume out of order on the main executor. A stale snapshot must not
        // hide a later saved artwork or queued request.
        guard Self.acceptsManifest(updated, current: manifest) else { return }
        manifest = updated
        audio?.synchronize(updated)
    }

    private static func verificationMetadataOnly(_ old: [ProjectAsset], _ new: [ProjectAsset]) -> Bool {
        guard old.count == new.count else { return false }
        for (before, after) in zip(old, new) {
            var oldAsset = before, newAsset = after
            oldAsset.fileLocations = nil; newAsset.fileLocations = nil
            guard oldAsset == newAsset else { return false }
            switch (before.fileLocations, after.fileLocations) {
            case (nil, nil): break
            case (nil, let current?):
                // Legacy package copies gain their first placement after a matching digest.
                guard current.locations.count == 1, current.preferredLocationID == before.id,
                      current.locations[0].id == before.id, current.locations[0].role == .projectCopy,
                      current.locations[0].url == nil, current.locations[0].bookmark == nil else { return false }
            case (let prior?, let current?):
                guard prior.sha256 == current.sha256, prior.byteCount == current.byteCount,
                      prior.preferredLocationID == current.preferredLocationID,
                      prior.locations.count == current.locations.count else { return false }
                for (previousLocation, currentLocation) in zip(prior.locations, current.locations) {
                    var comparison = currentLocation
                    comparison.fingerprint = previousLocation.fingerprint
                    comparison.lastVerifiedAt = previousLocation.lastVerifiedAt
                    guard comparison == previousLocation else { return false }
                }
            case (_?, nil): return false
            }
        }
        return true
    }

    /// Reconcile a file operation on the captured Store without reloading the workflow draft.
    public func refreshAfterFileOperation(store changedStore: ProjectStore, instanceID: UUID,
                                          refreshMedia: Bool = true) async {
        guard store === changedStore, manifest?.effectiveInstanceID == instanceID else { return }
        let snapshot = await changedStore.snapshot()
        guard store === changedStore, manifest?.effectiveInstanceID == instanceID,
              snapshot.effectiveInstanceID == instanceID else { return }
        let needsMediaRefresh = refreshMedia || !Self.verificationMetadataOnly(manifest?.assets ?? [], snapshot.assets)
        applyManifest(snapshot)
        if let workflow { await workflow.refreshAvailableAssets(instanceID: instanceID) }
        guard store === changedStore, manifest?.effectiveInstanceID == instanceID else { return }
        if needsMediaRefresh { await refreshAssets() }
    }

    /// A manual backup deliberately includes the live canvas draft from this exact project instance.
    public func saveWorkflowForBackup(store captured: ProjectStore, instanceID: UUID) async throws {
        guard store === captured, manifest?.effectiveInstanceID == instanceID,
              !isChangingProject, !closePending else { throw WorkflowIssue("项目已切换；备份未创建。", code: "state.failure.projectChangedBackupNotCreated") }
        if let workflow {
            guard workflow.services.store === captured, workflow.projectInstanceID == instanceID else {
                throw WorkflowIssue("流程所属项目已改变；备份未创建。", code: "state.failure.workflowProjectChangedBackupNotCreated")
            }
            try await workflow.saveExplicitEdits()
        }
        if let projectQuick {
            guard projectQuick.store === captured else { throw WorkflowIssue("快速草稿所属项目已改变。", code: "state.failure.quickDraftProjectChanged") }
            try await projectQuick.flush()
        }
        if let chat {
            guard chat.store === captured else { throw WorkflowIssue("聊天所属项目已改变。", code: "state.failure.chatProjectChanged") }
            try await chat.prepareForBackup()
        }
        try Task.checkCancellation()
        guard store === captured, manifest?.effectiveInstanceID == instanceID,
              !isChangingProject, !closePending else { throw WorkflowIssue("项目已切换；备份未创建。", code: "state.failure.projectChangedBackupNotCreated") }
    }

    public func closeProject() async { _ = await requestClose() }

    /// App-level Quit only: do not confuse a read-only model validation lease
    /// with an active inference. Reopen admission if any later save gate refuses.
    public static func drainModelReadinessForTermination() async { await WorkflowModelReadiness.suspendAndDrain() }
    public static func resumeModelReadinessAfterTerminationCancelled() { WorkflowModelReadiness.resumeAdmission() }

    /// App termination's reversible preflight for the automatic workspace. Keep its Store
    /// and borrowed runtime usable until every other application owner has accepted Quit.
    public func prepareInternalForTermination() async -> Bool {
        // Reversible Quit preflight: other owners may still refuse termination.
        if let temporaryChatSession, !(await temporaryChatSession.prepareInternalForTermination()) { return false }
        guard isInternalWorkspace, !isRegisteringTextModel, !isRegisteringAudioModel,
              !isRegisteringVideoModel, !isChangingProject, !closePending,
              workflow?.hasPendingSaves != true, chat?.pendingSaveAttemptID == nil, text?.hasPendingCandidate != true else { return false }
        closePending = true; isChangingProject = true
        defer { closePending = false; isChangingProject = false; workflow?.cancelClosing(); audio?.resumeAdmissions() }
        guard await prepareOwnedAudioNavigation(), await drainForClose() else { return false }
        do {
            _ = await workflowOpenTask?.collectionWrite?.value
            try await workflow?.prepareForClose()
            try await chat?.prepareForTermination()
            if let store {
                try await flushDraft(to: store)
                for (id, outcome) in pendingSaves {
                    try await persist(id: id, outcome: outcome, store: store)
                    pendingSaves.removeValue(forKey: id)
                }
            }
            return true
        } catch { report(error, context: "退出前保存未完成", contextCode: "state.context.saveBeforeQuitIncomplete"); return false }
    }

    /// Used by project switching and native window/application close delegates.
    public func requestClose(decision: ProjectCloseDecision? = nil) async -> Bool {
        guard !isChangingProject else { return false }
        isChangingProject = true
        defer { isChangingProject = false }
        return await closeForProjectChange(decision: decision)
    }

    // The caller owns isChangingProject through close and any following activation.
    private func closeForProjectChange(decision: ProjectCloseDecision? = nil,
        confirmUnsaved: (@MainActor () async -> ProjectSwitchDecision)? = nil) async -> Bool {
        guard !closePending else { return false }
        if isRegisteringTextModel || isRegisteringAudioModel || isRegisteringVideoModel { return false }
        if chat?.pendingSaveAttemptID != nil { reportIssue(WorkflowIssue("聊天仍有待保存结果，请恢复保存后关闭。", code: "state.notice.chatSaveBeforeClose")); return false }
        if projectQuick?.pendingSaveRunID != nil { reportIssue(WorkflowIssue("本项目快速生成仍有待保存结果，请恢复保存后关闭。", code: "state.notice.quickSaveBeforeClose")); return false }
        if workflow?.hasPendingSaves == true { reportIssue(WorkflowIssue("流程仍有待保存结果，请恢复保存后关闭。", code: "state.notice.workflowSaveBeforeClose")); return false }
        if text?.hasPendingCandidate == true {
            reportIssue(WorkflowIssue("请先接受或拒绝文字候选，再关闭项目。正文可以随时保存。", code: "state.notice.textDecisionBeforeClose"))
            return false
        }
        closePending = true
        defer { closePending = false }
        // The old store, its lease and every visible editor stay attached until the choice
        // is settled. Do not let a debounce silently save the draft behind the sheet.
        let oldStore = store
        var asking = false
        var discardEdits = false
        defer {
            if asking, let oldStore, store === oldStore { resumeProjectSwitchAutosaves() }
        }
        if let confirmUnsaved, store != nil {
            // Resolve an active operation under its existing wait/cancel decision first.
            // Its immutable result is never part of a later decision to discard editor input.
            if isBusy {
                // An unrelated run must not reject editable audio notes merely because
                // its owner needs draining. Only a live capture must finish before waiting.
                if (audio?.requiresCaptureDrain == true || chatCapture != nil), !(await prepareOwnedAudioNavigation()) {
                    if let audio, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
                    return false
                }
                guard await drainForClose(decision: decision) else { audio?.resumeAdmissions(); return false }
                audio?.resumeAdmissions()
            }
            asking = true
            await pauseProjectSwitchAutosaves()
            if hasUnsavedDocumentEdits || workflow?.hasUnwrittenChanges == true
                || chat?.hasUnwrittenChanges == true || projectQuick?.hasUnwrittenChanges == true {
                switch await confirmUnsaved() {
                case .cancel: return false
                case .save:
                    if let audio, !(await audio.saveInputBeforeProjectSwitch()) {
                        if let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
                        return false
                    }
                case .discard: discardEdits = true
                }
            }
        }
        guard await prepareOwnedAudioNavigation(discardInputs: discardEdits) else {
            if let audio, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
            return false
        }
        guard await drainForClose(decision: decision) else { audio?.resumeAdmissions(); return false }
        if discardEdits && (text?.hasUnpublishedRewrite == true
            || textSources?.hasUnpublishedAnswer == true || chat?.saveIssue != nil
            || projectQuick?.saveIssue != nil || workflow?.hasPendingSaves == true) {
            audio?.resumeAdmissions()
            reportIssue(WorkflowIssue("请先恢复保存，避免重复计算。", code: "workflow.controller.recoverSaveBeforeCompute"))
            return false
        }
        return await closeDrainedProject(discardEdits: discardEdits)
    }

    private func drainForClose(decision: ProjectCloseDecision? = nil) async -> Bool {
        if isBusy {
            let selected = if let decision { decision } else { await closeDecision() }
            if selected == .keepOpen { return false }
            if selected == .cancel {
                await workflow?.cancel()
                await projectQuick?.cancel()
                await chat?.cancelAll()
                await cancelTextRewrite()
                for id in activeJobIDs { await cancel(id) }
            }
            while isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        }
        return true
    }

    /// A deterministic action for harnesses/tests that have already chosen to cancel.
    public func cancelAndCloseProject() async -> Bool {
        guard !isRegisteringTextModel, !isRegisteringAudioModel, !isRegisteringVideoModel, !isChangingProject, !closePending else { return false }
        closePending = true
        isChangingProject = true
        defer { closePending = false; isChangingProject = false }
        guard await prepareOwnedAudioNavigation() else {
            if let audio, let message = audio.errorMessage { reportIssue(.init(message, code: audio.errorCode, arguments: audio.errorArguments)) }
            return false
        }
        await workflow?.cancel()
        await projectQuick?.cancel()
        await chat?.cancelAll()
        await cancelTextRewrite()
        for id in activeJobIDs { await cancel(id) }
        while isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        return await closeDrainedProject()
    }

    private func pauseProjectSwitchAutosaves() async {
        draftWriter?.cancel()
        text?.pauseProjectSwitchAutosave()
        projectQuick?.pauseProjectSwitchAutosave()
        chat?.pauseProjectSwitchAutosave()
        await draftWriter?.value
        await draftWriteTail?.value
        await text?.waitForAdmittedWrites()
        await projectQuick?.waitForAdmittedWrites()
        await chat?.waitForAdmittedWrites()
        await audioCreationWriteTail?.value
        await videoCreationWriteTail?.value
    }

    private func resumeProjectSwitchAutosaves() {
        text?.resumeProjectSwitchAutosave()
        projectQuick?.resumeProjectSwitchAutosave()
        chat?.resumeProjectSwitchAutosave()
        if activeDocument?.kind == .image && activeDocument?.draft != draft {
            scheduleImageDebounce()
        }
    }

    private func closeDrainedProject(discardEdits: Bool = false) async -> Bool {
        await drainVideoPreview()
        if text?.hasPendingCandidate == true {
            reportIssue(WorkflowIssue("请先接受或拒绝文字候选，再关闭项目。", code: "state.notice.textDecisionBeforeCloseBrief"))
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
            workflowCapture = nil; workflowRecordingNodeID = nil; workflowPreviewReference = nil; workflowPreviewRequestID = nil
            stopVideoPreview()
            await access.release(videoModelLease)
            videoModelLease = nil; videoReference = nil
            videoCreationContextID = UUID(); videoCreationDocumentID = nil
            videoCreationDraft = nil; videoCreationPersistedRevision = nil
            videoModelStatus = "选择已准备的 Wan2.1 T2V-1.3B 模型"; videoModelStatusCode = "state.status.chooseWan"
            audioCreationTransport.shutdown()
            await access.release(audioModelLease)
            audioModelLease = nil
            audioReference = nil
            await access.release(musicModelLease)
            musicModelLease = nil
            musicReference = nil
            musicModelStatus = "选择已安装的 Magenta RealTime 2 small 模型"; musicModelStatusCode = "state.status.chooseMRT"
            audioCreationContextID = UUID()
            audioCreationDocumentID = nil
            audioCreationDraft = nil
            audioCreationPersistedRevision = nil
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
            textContextID = UUID()
            text = nil
            textSources = nil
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


    private func navigationReady() -> Bool {
        guard !isTextWorking, !isRegisteringTextModel, !isRegisteringAudioModel, !isRegisteringVideoModel, text?.hasPendingCandidate != true else {
            reportIssue(WorkflowIssue("请先取消并等待改写结束，或接受／拒绝文字候选，再切换文档。", code: "state.notice.textDecisionBeforeSwitch"))
            return false
        }
        if let issue = audio?.navigationBlockIssue {
            presentDocumentError(issue)
            return false
        }
        return true
    }

    /// Audio navigation publishes the recording before releasing this chat's capture owner.
    /// Closing or changing documents must not start recognition as a side effect.
    private func prepareOwnedAudioNavigation(discardInputs: Bool = false) async -> Bool {
        let capturedID = chatCapture?.id
        guard await audio?.prepareForNavigation(discardInputs: discardInputs) != false else { return false }
        if let capturedID, chatCapture?.id == capturedID {
            chatCapture = nil; chatRecordingSessionID = nil
        }
        return true
    }

    private func prepareAudioNavigation() async throws {
        await drainVideoPreview()
        audioCreationTransport.stopPlayback()
        await cancelPitchAnalysis()
        if let id = activeDocumentID, activeDocument?.audioDraft != nil, let store {
            applyManifest(try await store.invalidatePitchCandidates(documentID: id))
        }
        guard await prepareOwnedAudioNavigation() else {
            throw ProjectStoreError.invalidTransition
        }
    }

    public func createTextDocument(name: String = "新文稿") async {
        guard navigationReady(), let store, !isChangingProject, !closePending,
              session?.textBackendID != nil else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createTextDocument(name: name))
            showingAllArtworks = false
            loadActiveDocument()
        } catch { audio?.resumeAdmissions(); report(error, context: "无法新建文稿，当前输入已保留", contextCode: "state.context.newDocumentFailed") }
    }

    public func editText(_ value: String, documentID: UUID) {
        guard !isChangingProject, !closePending, activeDocumentID == documentID, textSources?.isSaving != true else { return }
        text?.edit(value, documentID: documentID)
        if let text { textSources?.synchronizeTarget(text.editor.document) }
    }
    public func selectText(_ range: NSRange, documentID: UUID) {
        guard !isChangingProject, !closePending, activeDocumentID == documentID else { return }
        text?.select(range, documentID: documentID)
    }
    public func saveText() async {
        do {
            try await text?.flush()
            if let text { textSources?.synchronizeTarget(text.editor.document) }
            try await textSources?.flush()
        }
        catch { report(error, context: "正文尚未保存，输入仍在当前窗口", contextCode: "state.context.bodySavePending") }
    }
    public func registerTextModel(at url: URL) async {
        guard !isBusy, !isChangingProject, !closePending, !isRegisteringTextModel,
              let registeredSession = session, let validator = registeredSession.validateTextModel else { return }
        let registeredStore = store
        isRegisteringTextModel = true
        defer { isRegisteringTextModel = false }
        do {
            let lease = try await access.acquire(selected: url)
            do {
                let reference = try await validator(lease.url)
                guard store === registeredStore, !closePending else {
                    await access.release(lease); return
                }
                try rememberCurrentWorkflowModels()
                try WorkflowModelBookmarks(settings: settings).remember(
                    identity: "text:" + (reference.revision ?? reference.directory.lastPathComponent),
                    kind: .text, name: reference.directory.lastPathComponent, bookmark: lease.bookmark)
                await access.release(textModelLease)
                textModelLease = lease
                textReference = reference
                settings.set(lease.bookmark, forKey: "workbench.textModelBookmark.v1")
                textModelState = (try? TextModelProfiles.modelStatus(for: reference)) ?? .unregistered
            } catch { await access.release(lease); throw error }
        } catch { report(error, context: "文字模型未能登记，未下载或更改任何权重", contextCode: "state.context.textModelRegistrationFailed") }
    }
    public func rewriteText() async {
        guard canRewriteText, let controller = text, let reference = textReference,
              let validator = session?.validateTextModel else { return }
        isTextWorking = true
        let work = Task { [self] in
            defer { isTextWorking = false; textWork = nil }
            await controller.rewrite(using: reference) { reference in
                try await validator(reference.directory)
            }
        }
        textWork = work
        await work.value
    }
    public func cancelTextRewrite() async {
        let work = textWork
        work?.cancel()
        await text?.cancel()
        await textSources?.cancel()
        await work?.value
    }

    public var canAskTextSources: Bool {
        textSourcesEnabled && creatorMode == .text && textSources?.canAsk == true && textReference != nil &&
        !isBusy && !isChangingProject && !closePending && !isRegisteringTextModel &&
        text?.hasPendingCandidate != true && !showingAllArtworks && textConfigurationError == nil
    }

    public func importTextSource(at url: URL, documentID: UUID, epoch: UInt64) async {
        guard textSourcesEnabled, navigationEpoch == epoch, activeDocumentID == documentID,
              !isChangingProject, !closePending, textSources?.isSaving != true else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let source = try await Task.detached { try TextSourceReader.read(at: url) }.value
            guard navigationEpoch == epoch, activeDocumentID == documentID, !isChangingProject, !closePending else { return }
            textSources?.addSource(source)
        } catch { report(error, context: "资料未导入，原始文件保持不变", contextCode: "state.context.sourceImportFailed") }
    }

    public func askTextSources() async {
        guard canAskTextSources, let controller = textSources, let text, let reference = textReference,
              let validator = session?.validateTextModel else { return }
        let inputRevision = controller.notebook.inputRevision
        let targetRevision = text.editor.document.revision
        isTextWorking = true
        let work = Task { [self] in
            defer { isTextWorking = false; textWork = nil }
            do {
                try await text.flush(); try Task.checkCancellation()
                guard controller.notebook.inputRevision == inputRevision,
                      text.editor.document.revision == targetRevision else { throw TextSourcesError.stale }
                controller.synchronizeTarget(text.editor.document)
                let profile = try TextModelProfiles.profile(forRevision: reference.revision)
                let modelID = "registered:" + (profile?.id.replacingOccurrences(of: "/", with: ":") ?? "local-text")
                await controller.ask(using: reference, modelID: modelID) { try await validator($0.directory) }
            } catch { report(error, context: "提问未开始，原稿与资料已保留", contextCode: "state.context.questionNotStarted") }
        }
        textWork = work; await work.value
    }

    public func acceptTextSources(id: UUID) async {
        guard !isBusy, !isChangingProject, !closePending, let text, let controller = textSources else { return }
        controller.synchronizeTarget(text.editor.document)
        await controller.accept(id: id)
    }
    public func undoTextSources() async {
        guard !isBusy, !isChangingProject, !closePending, let text, let controller = textSources else { return }
        controller.synchronizeTarget(text.editor.document)
        await controller.undo()
    }
    public func acceptTextRewrite() { guard textSources?.isSaving != true else { return }; text?.accept(); synchronizeSourcesTarget() }
    private func synchronizeSourcesTarget() { if let text { textSources?.synchronizeTarget(text.editor.document) } }

    // AW1: generation documents share the authoritative runtime and project task journal.
    public var audioCreationCandidates: [ProjectAsset] {
        guard activeDocument?.audioCreation != nil, let manifest else { return [] }
        let jobs = Set(documentJobs.map(\.id))
        return manifest.assets.filter { $0.mediaType == "audio/wav" && $0.jobID.map(jobs.contains) == true }
    }
    public var audioCreationSource: ProjectAsset? {
        guard let id = activeDocument?.sourceAssetID else { return nil }
        return manifest?.assets.first { $0.id == id && $0.metadata.audio != nil }
    }
    public var audioCreationConfigurationError: String? {
        guard let draft = audioCreationDraft,
              let capability = draft.profile == .conditionedMusic ? musicCapability : audioCapability else { return nil }
        do {
            try draft.validateDuration(capability: capability, sourceFormat: audioCreationSource?.metadata.audio?.format)
            return nil
        } catch { return error.localizedDescription }
    }
    public var canGenerateAudioCreation: Bool {
        creatorMode == .audio && audioEnabled && audioCreationDraft != nil && selectedAudioReference != nil && selectedAudioBackendID != nil
            && !isBusy && !isChangingProject && !closePending && !isRegisteringAudioModel && pendingSaves.isEmpty
            && !showingAllArtworks && audioCreationConfigurationError == nil
    }
    public func updateAudioCreationDraft(_ value: AudioCreationDraft, contextID: UUID, documentID: UUID) {
        guard contextID == audioCreationContextID, documentID == activeDocumentID,
              activeDocument?.audioCreation != nil, !isBusy, !isChangingProject, !closePending,
              var previous = audioCreationDraft else { return }
        // A native panel can cause a field to commit the same input again. Preserve
        // the captured revision for a true no-op, but never for actual edits or ABA.
        guard !previous.hasSameEditableRepresentation(as: value) else { return }
        let decisions = previous.rejectedAssetIDs
        previous = value
        previous.rejectedAssetIDs = decisions
        previous.revision = UUID()
        audioCreationDraft = previous
    }

    private func queueAudioCreationSave(_ value: AudioCreationDraft, documentID: UUID,
                                       store: ProjectStore) -> Task<ProjectManifest, Error> {
        let preceding = audioCreationWriteTail
        let context = audioCreationContextID
        let write = Task { [self] in
            if let preceding { await preceding.value }
            guard self.store === store, context == audioCreationContextID else { throw CancellationError() }
            let snapshot = await store.snapshot()
            guard let current = snapshot.documents.first(where: { $0.id == documentID })?.audioCreation else {
                throw ProjectStoreError.missingDocument
            }
            // A previously accepted decision cannot be overwritten by stale editor input.
            guard current.rejectedAssetIDs == value.rejectedAssetIDs else {
                throw ProjectStoreError.externalModification
            }
            let result: ProjectManifest
            if current == value { result = snapshot }
            else {
                guard documentID == audioCreationDocumentID,
                      current.revision == audioCreationPersistedRevision else {
                    throw ProjectStoreError.externalModification
                }
                result = try await store.saveAudioCreation(value, documentID: documentID,
                                                          expectedRevision: current.revision)
            }
            guard self.store === store, context == audioCreationContextID else { throw CancellationError() }
            applyManifest(result)
            if audioCreationDocumentID == documentID { audioCreationPersistedRevision = value.revision }
            return result
        }
        audioCreationWriteTail = Task { _ = try? await write.value }
        return write
    }

    private func flushAudioCreation(to store: ProjectStore) async throws {
        guard let documentID = audioCreationDocumentID, documentID == activeDocumentID else { return }
        repeat {
            guard let value = audioCreationDraft else { return }
            _ = try await queueAudioCreationSave(value, documentID: documentID, store: store).value
            if audioCreationDraft?.revision == value.revision { return }
        } while self.store === store && activeDocumentID == documentID
    }

    @discardableResult public func saveAudioCreation(contextID: UUID, documentID: UUID) async -> Bool {
        guard contextID == audioCreationContextID, documentID == activeDocumentID,
              let store, !isChangingProject, !closePending else { return false }
        do { try await flushAudioCreation(to: store); return true }
        catch { report(error, context: "声音创作尚未保存，原件与输入均保留", contextCode: "state.context.audioCreationSavePending"); return false }
    }

    public func createAudioCreation(sourceAssetID: UUID? = nil) async {
        guard audioEnabled, navigationReady(), let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            audioCreationTransport.stopPlayback()
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createAudioCreation(name: creationText("project.creation.audio", "Audio Creation"), sourceAssetID: sourceAssetID))
            showingAllArtworks = false
            loadActiveDocument()
        } catch { audio?.resumeAdmissions(); report(error, context: "声音创作未能新建；已有作品未改变", contextCode: "state.context.audioCreationFailed") }
    }

    public func registerAudioModel(at url: URL) async {
        let profile = audioCreationDraft?.profile ?? .stableAudio
        guard let session,
              let validate = (profile == .conditionedMusic ? session.validateMusicModel : session.validateAudioModel), !isBusy,
              !isChangingProject, !closePending, !isRegisteringAudioModel else {
            reportIssue(WorkflowIssue("本地声音引擎尚未就绪，当前没有开始加载或生成。", code: "state.notice.audioEngineNotReady"))
            return
        }
        isRegisteringAudioModel = true
        defer { isRegisteringAudioModel = false }
        let context = audioCreationContextID
        do {
            let lease = try await access.acquire(selected: url)
            do {
                let reference = try await validate(lease.url)
                guard context == audioCreationContextID,
                      profile == (audioCreationDraft?.profile ?? .stableAudio) else { throw CancellationError() }
                if profile == .conditionedMusic {
                    await access.release(musicModelLease)
                    musicModelLease = lease
                    musicReference = reference
                    settings.set(lease.bookmark, forKey: "workbench.musicModelBookmark.v1")
                    musicModelStatus = "旋律器乐模型已校验 · 近似旋律控制 · 48 kHz"; musicModelStatusCode = "state.status.musicChecked"
                } else {
                    await access.release(audioModelLease)
                    audioModelLease = lease
                    audioReference = reference
                    settings.set(lease.bookmark, forKey: "workbench.audioModelBookmark.v1")
                    stableAudioModelStatus = "本地声音模型已校验；支持提示生成、参考变体和区间重绘"; stableAudioModelStatusCode = "state.status.audioChecked"
                }
            } catch { await access.release(lease); throw error }
        } catch { report(error, context: "声音模型未能就绪，已有作品保持不变", contextCode: "state.context.audioModelUnavailable") }
    }

    public func generateAudioCreation(contextID: UUID, documentID: UUID) async {
        guard contextID == audioCreationContextID, documentID == activeDocumentID,
              canGenerateAudioCreation, let value = audioCreationDraft,
              let reference = selectedAudioReference, let store, let session,
              let backendID = selectedAudioBackendID else { return }
        let sourceID = activeDocument?.sourceAssetID
        let id = UUID()
        let saved = queueAudioCreationSave(value, documentID: documentID, store: store)
        activeJobIDs.insert(id)
        liveStates[id] = .queued
        phases[id] = "正在保存声音任务"; phaseCodes[id] = "savingAudioTask"
        audioCreationTransport.stopPlayback()
        stopVideoPreview()
        startPolling()
        let preceding = admissionTail
        audioAdmissionDocuments[id] = documentID
        let admission = Task { [self] in
            defer {
                audioAdmissions.removeValue(forKey: id)
                audioAdmissionDocuments.removeValue(forKey: id)
            }
            if let preceding { await preceding.value }
            do {
                try Task.checkCancellation()
                _ = try await saved.value
                try Task.checkCancellation()
                let source: AudioSourceReference?
                if value.operation == .generate { source = nil }
                else {
                    guard let sourceID else { throw AudioMediaError.unavailable("此操作需要参考原声", presentationCode: "media.audio.unavailable.referenceAudioRequired") }
                    source = try await store.prepareAudioCreationSource(assetID: sourceID, runID: id)
                }
                try Task.checkCancellation()
                let input = try value.makeRequest(source: source)
                let request = InferenceRequest(id: id, model: reference, input: .audio(input),
                    loadingSelection: input.diffusion?.loadingStrategy == nil ? .automatic : nil)
                await admit(request, documentID: documentID, savedDraft: saved, store: store,
                            session: session, backendID: backendID)
            } catch {
                await removeActive(id)
                phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id)
                liveStates.removeValue(forKey: id)
                report(error, context: "声音任务未提交，原声和已有候选没有改变", contextCode: "state.context.audioTaskNotSubmitted")
            }
        }
        audioAdmissions[id] = admission
        admissionTail = admission
        await admission.value
    }

    public func cancelAudioCreation(contextID: UUID, documentID: UUID) async {
        guard contextID == audioCreationContextID, documentID == activeDocumentID else { return }
        let journalIDs = Set(documentJobs.map(\.id))
        let ids = activeJobIDs.filter {
            journalIDs.contains($0) || audioAdmissionDocuments[$0] == documentID
        }
        for id in ids { await cancel(id) }
    }

    public func mutateAudioCreationCandidate(_ action: AudioCreationCandidateAction,
                                             contextID: UUID, documentID: UUID) async {
        guard contextID == audioCreationContextID, documentID == activeDocumentID,
              activeDocument?.audioCreation != nil, let store, !isBusy,
              !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await flushAudioCreation(to: store)
            let updated: ProjectManifest
            switch action {
            case .select(let id): updated = try await store.setSelectedAsset(id, documentID: documentID)
            case .adopt(let id): updated = try await store.adoptAsset(id: id, documentID: documentID)
            case .reject(let id, let rejected):
                updated = try await store.setAudioCandidateRejected(id: id, rejected: rejected, documentID: documentID)
            }
            guard contextID == audioCreationContextID, self.store === store else { return }
            applyManifest(updated)
            audioCreationDraft = activeDocument?.audioCreation
            audioCreationPersistedRevision = audioCreationDraft?.revision
            selectedAssetID = activeDocument?.selectedAssetID
        } catch { report(error, context: "候选选择未保存，原件与已有作品均保留", contextCode: "state.context.candidateSelectionSaveFailed") }
    }

    public func playAudioCreationAsset(id: UUID, contextID: UUID, documentID: UUID) async {
        guard contextID == audioCreationContextID, documentID == activeDocumentID,
              !isBusy, !isChangingProject, !closePending, let store,
              let asset = ([audioCreationSource].compactMap { $0 } + audioCreationCandidates).first(where: { $0.id == id }) else { return }
        do {
            let inspection = try await store.inspectAudioAsset(id: id)
            let url = try await store.assetURL(for: asset)
            guard contextID == audioCreationContextID, documentID == activeDocumentID, self.store === store,
                  !isChangingProject, !closePending else { return }
            await drainVideoPreview()
            guard contextID == audioCreationContextID, documentID == activeDocumentID,
                  self.store === store, !isChangingProject, !closePending else { return }
            audio?.transport.stopPlayback()
            workflowPreviewRequestID = nil; workflowPreviewReference = nil
            try audioCreationTransport.preparePlayback(url: url, format: inspection.format,
                policy: asset.metadata.audio?.origin == .modelGenerated ? .generated : .original)
            try audioCreationTransport.play()
        } catch { report(error, context: "试听未开始；文件没有改变", contextCode: "state.context.auditionNotStarted") }
    }

    public func exportAudioCreationAsset(id: UUID, to url: URL, contextID: UUID, documentID: UUID) async {
        guard contextID == audioCreationContextID, documentID == activeDocumentID, let store,
              !isChangingProject, !closePending,
              id == audioCreationSource?.id || audioCreationCandidates.contains(where: { $0.id == id }) else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do { try await store.exportAudioAsset(id: id, to: url) }
        catch { report(error, context: "声音导出未完成，原件与已有目标未被覆盖", contextCode: "state.context.audioExportIncomplete") }
    }

    public var videoCreationCandidates: [ProjectAsset] {
        guard let document = presentedDocument, document.kind == .video, let manifest else { return [] }
        let jobs = Set(manifest.jobs.filter { $0.documentID == document.id }.map(\.id))
        return manifest.assets.filter { $0.metadata.video != nil && $0.jobID.map(jobs.contains) == true }
    }
    public var videoConfigurationError: String? {
        guard let value = videoCreationDraft else { return "请新建视频创作。" }
        do {
            _ = try value.makeRequest(capability: videoCapability)
            _ = try value.selectedMemoryBudgetBytes()
            return nil
        } catch { return error.localizedDescription }
    }
    public var canGenerateVideoCreation: Bool {
        creatorMode == .video && videoCreationDraft != nil && videoReference != nil && session?.videoBackendID != nil
            && !isBusy && !isChangingProject && !closePending && !isRegisteringVideoModel && pendingSaves.isEmpty
            && !showingAllArtworks && videoConfigurationError == nil
    }
    public func stopVideoPreview() {
        videoPreviewIdentity = UUID()
        videoPreviewURL = nil
        if let inspection = videoPreviewInspection {
            inspection.cancel()
            let preceding = videoPreviewDrain
            videoPreviewDrain = Task {
                if let preceding { await preceding.value }
                _ = await inspection.result
            }
            videoPreviewInspection = nil
        }
    }

    private func drainVideoPreview() async {
        stopVideoPreview()
        if let pending = videoPreviewDrain { await pending.value }
    }

    public var videoCreationSaveStatus: String {
        videoCreationDraft?.revision == videoCreationPersistedRevision ? "创作条件已保存" : "创作条件尚未保存"
    }

    public func updateVideoCreationDraft(_ value: VideoCreationDraft, contextID: UUID, documentID: UUID,
                                         navigationEpoch: UInt64) {
        guard creatorMode == .video, navigationEpoch == self.navigationEpoch,
              contextID == videoCreationContextID, documentID == activeDocumentID,
              activeDocument?.videoCreation != nil, !isChangingProject, !closePending,
              var previous = videoCreationDraft else { return }
        // A native panel can cause a field to commit the same input again. Preserve
        // the captured revision for a true no-op, but never for actual edits or ABA.
        guard !previous.hasSameEditableRepresentation(as: value) else { return }
        let decisions = previous.rejectedAssetIDs
        previous = value
        previous.rejectedAssetIDs = decisions
        previous.revision = UUID()
        videoCreationDraft = previous
    }

    private func queueVideoCreationSave(_ value: VideoCreationDraft, documentID: UUID,
                                       store: ProjectStore) -> Task<ProjectManifest, Error> {
        let preceding = videoCreationWriteTail
        let context = videoCreationContextID
        let write = Task { [self] in
            if let preceding { await preceding.value }
            guard self.store === store, context == videoCreationContextID else { throw CancellationError() }
            let snapshot = await store.snapshot()
            guard let current = snapshot.documents.first(where: { $0.id == documentID })?.videoCreation else {
                throw ProjectStoreError.missingDocument
            }
            // A previously accepted decision cannot be overwritten by stale editor input.
            guard current.rejectedAssetIDs == value.rejectedAssetIDs else {
                throw ProjectStoreError.externalModification
            }
            let result: ProjectManifest
            if current == value { result = snapshot }
            else {
                guard documentID == videoCreationDocumentID,
                      current.revision == videoCreationPersistedRevision else {
                    throw ProjectStoreError.externalModification
                }
                result = try await store.saveVideoCreation(value, documentID: documentID,
                                                          expectedRevision: current.revision)
            }
            guard self.store === store, context == videoCreationContextID else { throw CancellationError() }
            applyManifest(result)
            if videoCreationDocumentID == documentID { videoCreationPersistedRevision = value.revision }
            return result
        }
        videoCreationWriteTail = Task { _ = try? await write.value }
        return write
    }

    private func flushVideoCreation(to store: ProjectStore) async throws {
        guard let documentID = videoCreationDocumentID, documentID == activeDocumentID else { return }
        repeat {
            guard let value = videoCreationDraft else { return }
            _ = try await queueVideoCreationSave(value, documentID: documentID, store: store).value
            if videoCreationDraft?.revision == value.revision { return }
        } while self.store === store && activeDocumentID == documentID
    }

    @discardableResult public func saveVideoCreation(contextID: UUID, documentID: UUID) async -> Bool {
        guard contextID == videoCreationContextID, documentID == activeDocumentID,
              let store, !isChangingProject, !closePending else { return false }
        do { try await flushVideoCreation(to: store); return true }
        catch { report(error, context: "视频创作尚未保存，原件与输入均保留", contextCode: "state.context.videoCreationSavePending"); return false }
    }

    public func createVideoCreation() async {
        guard navigationReady(), let store, !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            stopVideoPreview()
            try await prepareAudioNavigation()
            try await flushDraft(to: store)
            applyManifest(try await store.createVideoCreation(name: creationText("project.creation.video", "Video Creation")))
            showingAllArtworks = false
            loadActiveDocument()
        } catch { audio?.resumeAdmissions(); report(error, context: "视频创作未能新建；已有作品未改变", contextCode: "state.context.videoCreationFailed") }
    }

    public func registerVideoModel(at url: URL) async {
        guard let runtime = session, let validate = runtime.validateVideoModel,
              !isBusy, !isChangingProject, !closePending, !isRegisteringVideoModel else {
            reportIssue(WorkflowIssue("本地视频引擎尚未就绪或有任务正在运行；没有开始加载模型。", code: "state.notice.videoEngineNotReady"))
            return
        }
        isRegisteringVideoModel = true
        defer { isRegisteringVideoModel = false }
        let context = videoCreationContextID
        do {
            let lease = try await access.acquire(selected: url)
            do {
                let reference = try await validate(lease.url)
                guard context == videoCreationContextID, self.session?.videoBackendID == runtime.videoBackendID else {
                    throw CancellationError()
                }
                await access.release(videoModelLease)
                guard context == videoCreationContextID, self.session?.videoBackendID == runtime.videoBackendID,
                      !isChangingProject, !closePending else { throw CancellationError() }
                videoModelLease = lease; videoReference = reference
                settings.set(lease.bookmark, forKey: "workbench.videoModelBookmark.v1")
                videoModelStatus = "Wan2.1 T2V-1.3B · BF16 文本/扩散，FP32 解码 · 无音轨"; videoModelStatusCode = "state.status.wanChecked"
            } catch { await access.release(lease); throw error }
        } catch { report(error, context: "视频模型未能就绪，已有作品保持不变", contextCode: "state.context.videoModelUnavailable") }
    }

    public func generateVideoCreation(contextID: UUID, documentID: UUID) async {
        guard contextID == videoCreationContextID, documentID == activeDocumentID,
              canGenerateVideoCreation, let value = videoCreationDraft,
              let reference = videoReference, let store, let session,
              let backendID = session.videoBackendID else { return }
        let id = UUID()
        let saved = queueVideoCreationSave(value, documentID: documentID, store: store)
        activeJobIDs.insert(id)
        liveStates[id] = .queued
        phases[id] = "正在保存视频任务"; phaseCodes[id] = "savingVideoTask"
        stopVideoPreview()
        audioCreationTransport.stopPlayback()
        audio?.transport.stopPlayback()
        startPolling()
        let preceding = admissionTail
        videoAdmissionDocuments[id] = documentID
        let admission = Task { [self] in
            defer {
                videoAdmissions.removeValue(forKey: id)
                videoAdmissionDocuments.removeValue(forKey: id)
            }
            if let preceding { await preceding.value }
            do {
                try Task.checkCancellation()
                _ = try await saved.value
                try Task.checkCancellation()
                let input = try value.makeRequest(capability: videoCapability)
                let request = InferenceRequest(id: id, model: reference, input: .video(input),
                                               memoryBudgetBytes: try value.selectedMemoryBudgetBytes(),
                                               loadingSelection: .automatic)
                await admit(request, documentID: documentID, savedDraft: saved, store: store,
                            session: session, backendID: backendID)
            } catch {
                await removeActive(id)
                phases.removeValue(forKey: id); phaseCodes.removeValue(forKey: id)
                liveStates.removeValue(forKey: id)
                report(error, context: "视频任务未提交，原输入和已有候选没有改变", contextCode: "state.context.videoTaskNotSubmitted")
            }
        }
        videoAdmissions[id] = admission
        admissionTail = admission
        await admission.value
    }

    public func cancelVideoCreation(contextID: UUID, documentID: UUID) async {
        guard contextID == videoCreationContextID, documentID == activeDocumentID else { return }
        let journalIDs = Set(documentJobs.map(\.id))
        let ids = activeJobIDs.filter {
            journalIDs.contains($0) || videoAdmissionDocuments[$0] == documentID
        }
        for id in ids { await cancel(id) }
    }

    public func mutateVideoCreationCandidate(_ action: VideoCreationCandidateAction,
                                             contextID: UUID, documentID: UUID) async {
        guard contextID == videoCreationContextID, documentID == activeDocumentID,
              activeDocument?.videoCreation != nil, let store, !isBusy,
              !isChangingProject, !closePending else { return }
        isChangingProject = true
        defer { isChangingProject = false }
        do {
            try await flushVideoCreation(to: store)
            let updated: ProjectManifest
            switch action {
            case .select(let id): updated = try await store.setSelectedAsset(id, documentID: documentID)
            case .adopt(let id): updated = try await store.adoptAsset(id: id, documentID: documentID)
            case .reject(let id, let rejected):
                updated = try await store.setVideoCandidateRejected(id: id, rejected: rejected, documentID: documentID)
            }
            guard contextID == videoCreationContextID, self.store === store else { return }
            applyManifest(updated)
            videoCreationDraft = activeDocument?.videoCreation
            videoCreationPersistedRevision = videoCreationDraft?.revision
            selectedAssetID = activeDocument?.selectedAssetID
            stopVideoPreview()
        } catch { report(error, context: "候选选择未保存，原件与已有作品均保留", contextCode: "state.context.candidateSelectionSaveFailed") }
    }

    public func previewVideoAsset(id: UUID, contextID: UUID, documentID: UUID) async {
        guard contextID == videoCreationContextID, documentID == activeDocumentID,
              !isBusy, !isChangingProject, !closePending, let store,
              videoCreationCandidates.contains(where: { $0.id == id }) else { return }
        stopVideoPreview()
        let preview = videoPreviewIdentity
        if let pending = videoPreviewDrain { await pending.value }
        guard preview == videoPreviewIdentity, contextID == videoCreationContextID,
              documentID == activeDocumentID, self.store === store, !isBusy,
              !isChangingProject, !closePending else { return }
        let inspection = Task { try await store.inspectVideoAsset(id: id) }
        videoPreviewInspection = inspection
        defer { if preview == videoPreviewIdentity { videoPreviewInspection = nil } }
        do {
            let url = try await inspection.value
            guard contextID == videoCreationContextID, documentID == activeDocumentID, self.store === store,
                  preview == videoPreviewIdentity, !isBusy, !isChangingProject, !closePending else { return }
            audio?.transport.stopPlayback(); audioCreationTransport.stopPlayback()
            videoPreviewURL = url
        } catch { if preview == videoPreviewIdentity { report(error, context: "视频预览未打开；文件没有改变", contextCode: "state.context.videoPreviewNotOpened") } }
    }

    private func report(_ error: Error, context: String, contextCode: String? = nil, code: String? = nil) {
        errorMessage = "\(context)。\n\(error.localizedDescription)"
        let presentation = WorkflowIssue.presentation(for: error)
        errorCode = code ?? contextCode ?? presentation?.code
        errorArguments = contextCode != nil || code != nil ? WorkflowIssue.causeArguments(for: error) : presentation?.arguments ?? [:]
    }
}

extension ProjectSession {
    /// Read only the existing preference records and already-held references.
    /// This does not restore bookmarks, enumerate directories, validate, or register.
    public func modelInventoryConfigurations() throws -> [ModelReadOnlyConfiguration] {
        let bookmarks = WorkflowModelBookmarks(settings: settings)
        var result: [ModelReadOnlyConfiguration] = []
        for entry in try bookmarks.entries() where try bookmarks.installation(for: entry.identity) == nil {
            let fingerprint = SHA256.hash(data: entry.bookmark).map { String(format: "%02x", $0) }.joined()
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
