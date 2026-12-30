import Foundation
import Observation

/// Coordinates compiled structured workflows; all expensive model work is still admitted by the shared InferenceRuntime.
@MainActor @Observable public final class WorkflowController {
    public let registry: WorkflowRegistry
    public internal(set) var pendingPausedStopRunID: UUID?
    public internal(set) var containerSubmissions: [WorkflowContainerSubmission] = [] { didSet { contentGeneration &+= 1 } }
    public internal(set) var batchStages: [WorkflowBatchStage] = [] { didSet { contentGeneration &+= 1; invalidateContainerStages(oldValue) } }
    public internal(set) var batchPauseRequested = false
    public internal(set) var activeBatchID: UUID?
    public private(set) var graphs: [WorkflowGraph] = [] {
        didSet { graphEditToken = UUID(); displayGraphGeneration &+= 1; contentGeneration &+= 1 }
    }
    // Local to this controller, including across reloads and Undo to the same saved revision.
    @ObservationIgnored private var graphEditToken = UUID()
    public internal(set) var runs: [WorkflowRun] = [] { didSet { displayHistoryGeneration &+= 1; contentGeneration &+= 1; invalidateContainerRuns(oldValue) } }
    public private(set) var tools: [WorkflowToolDefinition] = [] { didSet { if oldValue != tools { displayToolGeneration &+= 1 }; contentGeneration &+= 1 } }
    @ObservationIgnored var activeExecutor: WorkflowPlanExecutor? {
        didSet { if activeExecutor == nil { presentationHasExecutor = false } }
    }
    var presentationHasExecutor = false
    public var canPausePresentation: Bool {
        guard !batchPauseRequested, !cancelled else { return false }
        if activeBatchID != nil { return isRunning }
        guard presentationHasExecutor, !isSaving, let run = activePresentationRun else { return false }
        return run.status == .running && run.planCheckpoint?.state == .running
    }
    public internal(set) var collectionRequests: [WorkflowAssetCollectionRequest] = [] { didSet { contentGeneration &+= 1 } }
    public internal(set) var collectingAssets = false
    // Display epochs are owned by this project controller, bounded to its
    // current graph/run identities. They do not authorize any data mutation.
    private var containerNodeEpochs: [UUID: UInt64] = [:]
    private var containerRunEpochs: [UUID: UInt64] = [:]
    private var containerPlanEpoch: UInt64 = 0
    @ObservationIgnored private var containerClock: UInt64 = 0
    public func containerDisplayRevision(for node: WorkflowNode) -> [UInt64] {
        [containerNodeEpochs[node.id] ?? 0, containerPlanEpoch, displayToolGeneration] +
        (node.librarySources ?? []).compactMap { source -> UInt64? in
            guard case .runtime(let ref) = source else { return nil }
            return containerRunEpochs[ref.call.address.runID] ?? 0
        }
    }
    private func containerNodes(_ run: WorkflowRun) -> Set<UUID> {
        Set(run.graph.nodes.map(\.id) + (run.planCheckpoint?.records.map { $0.step.node.id } ?? []))
    }
    private func invalidateContainerRuns(_ old: [WorkflowRun]) {
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let current = Dictionary(uniqueKeysWithValues: runs.map { ($0.id, $0) })
        if let address = services.activity.current?.address {
            services.activity.reconcileWaiting(in: current[address.runID])
        }
        var affected = Set<UUID>()
        for id in Set(previous.keys).union(current.keys) {
            let before = previous[id], after = current[id]
            guard before != after else { continue }
            containerClock &+= 1; containerRunEpochs[id] = containerClock
            if var normalized = after, let before {
                // A waiting selection only changes its own card. All other
                // record/status/provenance changes invalidate the run's cards.
                let priorRecords = Dictionary(uniqueKeysWithValues: (before.planCheckpoint?.records ?? []).map { ($0.id, $0) })
                var draftNodes = Set<UUID>()
                if normalized.planCheckpoint != nil {
                    for i in normalized.planCheckpoint!.records.indices {
                        let record = normalized.planCheckpoint!.records[i]
                        if let prior = priorRecords[record.id] {
                            if record.step.containerSelectionDraft != prior.step.containerSelectionDraft { draftNodes.insert(record.step.node.id) }
                            normalized.planCheckpoint!.records[i].step.containerSelectionDraft = prior.step.containerSelectionDraft
                        }
                    }
                }
                for i in normalized.steps.indices {
                    normalized.steps[i].containerSelectionDraft = before.steps.first { $0.id == normalized.steps[i].id }?.containerSelectionDraft
                }
                if normalized == before { affected.formUnion(draftNodes); continue }
            }
            if let before { affected.formUnion(containerNodes(before)) }
            if let after { affected.formUnion(containerNodes(after)) }
        }
        if old.compactMap({ $0.planCheckpoint?.plan }) != runs.compactMap({ $0.planCheckpoint?.plan }) { containerPlanEpoch &+= 1 }
        containerClock &+= 1
        for id in affected { containerNodeEpochs[id] = containerClock }
        let live = Set(graphs.flatMap { $0.nodes.map(\.id) }).union(runs.reduce(into: Set<UUID>()) { $0.formUnion(containerNodes($1)) })
        containerNodeEpochs = containerNodeEpochs.filter { live.contains($0.key) }
        containerRunEpochs = containerRunEpochs.filter { current[$0.key] != nil }
    }
    private func invalidateContainerStages(_ old: [WorkflowBatchStage]) {
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let current = Dictionary(uniqueKeysWithValues: batchStages.map { ($0.id, $0) })
        var runIDs = Set<UUID>()
        for id in Set(previous.keys).union(current.keys) where previous[id] != current[id] {
            runIDs.formUnion(previous[id]?.attempts.map(\.runID) ?? [])
            runIDs.formUnion(current[id]?.attempts.map(\.runID) ?? [])
        }
        containerClock &+= 1
        for run in runs where runIDs.contains(run.id) {
            for node in containerNodes(run) { containerNodeEpochs[node] = containerClock }
        }
    }
    public func canEditContainerCall(_ call: WorkflowCallReference) -> Bool { !closed && !closing && activeRunID != call.address.runID }
    public internal(set) var assetCollection: WorkflowAssetCollection?
    var collectionWriting = false
    @ObservationIgnored var collectionUndo: [WorkflowAssetCollection] = []
    @ObservationIgnored var collectionRedo: [WorkflowAssetCollection] = []
    public private(set) var availableAssets: [ProjectAsset] = [] { didSet { displayAssetGeneration &+= 1 } }
    public private(set) var displayAssetGeneration: UInt64 = 0
    public var canReadLibraryMetadata: Bool { !closed && !closing }
    public private(set) var projectID: UUID?
    public private(set) var projectInstanceID: UUID?
    public private(set) var assetReferences: [UUID: WorkflowAssetReference] = [:]
    public var canEditLibraryMetadata: Bool { !closed && !closing && !externalOperationBusy() }
    public var canEditCanvas: Bool {
        !closed && !closing && !toolPublicationBusy && !externalOperationBusy() && readOnlyReason == nil &&
        (!isRunning || editingOriginalID != nil) && (graphs.isEmpty || graph != nil)
    }
    public var selectedGraphID: UUID? { didSet { if oldValue != selectedGraphID { bodyPath = []; selectedNodeIDs = [] } } }
    public private(set) var bodyPath: [WorkflowBodyLocation] = []
    public var selectedNodeIDs: Set<UUID> = []
    public var selectedNodeID: UUID?
    public internal(set) var isRunning = false
    private(set) var contentGeneration: UInt64 = 0
    private var savedContentGeneration: UInt64 = 0
    @ObservationIgnored private var savingToken = UUID()
    public var savePresentation: String {
        if isSaving { return "saving" }
        if hasSaveFailure { return "failed" }
        if services.hasPendingSaves { return isRunning ? "saving" : "unsaved" }
        return contentGeneration == savedContentGeneration ? "saved" : "unsaved"
    }
    public var hasSaveFailure: Bool {
        persistenceFailed || (services.hasPendingSaves && runs.contains { run in
            run.status == .saving && (run.planCheckpoint?.error != nil || run.steps.contains { $0.status == .saving && $0.error != nil })
        })
    }
    public var pausePendingPresentation: String? {
        guard isRunning, batchPauseRequested, !cancelled, !hasSaveFailure else { return nil }
        return activeBatchID == nil ? "pausePending" : "batchPausePending"
    }
    public private(set) var isSaving = false
    public private(set) var readOnlyReason: String? { didSet { readOnlyCode = nil; readOnlyArguments = nil } }
    public private(set) var readOnlyCode: String?
    public private(set) var readOnlyArguments: [String: String]?
    public var errorMessage: String? { didSet { errorCode = nil; errorArguments = nil; saveErrorCode = nil; saveErrorArguments = nil } }
    public internal(set) var errorCode: String?
    public internal(set) var errorArguments: [String: String]?
    public internal(set) var saveErrorCode: String?
    public internal(set) var saveErrorArguments: [String: String]?
    public func reportIssue(_ issue: DIssue) { let presentation = DIssue.presentation(for: issue) ?? issue; errorMessage = issue.reason; errorCode = presentation.code; errorArguments = presentation.arguments }
    public var mediaPreviewReference: WorkflowAssetReference?
    /// The existing project recording owner may temporarily reserve interactive work.
    @ObservationIgnored public var externalOperationBusy: () -> Bool = { false }
    public internal(set) var streamingText = ""
    public private(set) var presentedLanguageResult: WorkflowLanguageContent?
    public private(set) var presentedLanguageRunID: UUID?
    public private(set) var presentedLanguageStepID: UUID?

    public internal(set) var streamingStepID: UUID?
    public var activePresentationRun: WorkflowRun? {
        guard isRunning, let activeRunID else { return nil }
        return runs.first { $0.id == activeRunID }
    }
    public var visibleStreamingText: String {
        guard let id = activeRunID, runs.first(where: { $0.id == id })?.graph.id == selectedGraphID else { return "" }
        return streamingText
    }
    public internal(set) var progressMessage = "" { didSet { progressPresentation = nil } }
    public private(set) var progressPresentation: WorkflowProgressMessage? = .init("start")
    func setProgress(_ message: WorkflowProgressMessage) { progressMessage = ""; progressPresentation = message }
    public var textModelDescription = "尚未选择文字模型"
    public var imageModelDescription = "尚未选择图像模型"
    public var modelChoices: [WorkflowModelChoice] = []
    public private(set) var destinationDescription = "尚未选择导出目录"
    public var rootGraph: WorkflowGraph? { graphs.first { $0.id == selectedGraphID } }
    public var graph: WorkflowGraph? { rootGraph.flatMap { try? WorkflowGraphEditing.body(in: $0, path: bodyPath) } }
    public var selectedNode: WorkflowNode? { graph?.nodes.first { $0.id == selectedNodeID } }
    public var canUndo: Bool { canEditCanvas && undoStack.last.map(historyPreservesOriginal) == true }
    public var canRedo: Bool { canEditCanvas && redoStack.last.map(historyPreservesOriginal) == true }
    public var hasPendingSaves: Bool { services.hasPendingSaves || persistenceFailed }
    @ObservationIgnored public let services: WorkflowServices
    private struct EditSnapshot { var graphs: [WorkflowGraph]; var tools: [WorkflowToolDefinition] }
    private var editSnapshot: EditSnapshot { .init(graphs: graphs, tools: tools) }
    private(set) var toolPublicationBusy = false
    @ObservationIgnored private var undoStack: [EditSnapshot] = []
    @ObservationIgnored private var redoStack: [EditSnapshot] = []
    @ObservationIgnored private(set) var persistenceFailed = false
    @ObservationIgnored var cancelled = false
    @ObservationIgnored var activeRunID: UUID?
    // Set before execution can suspend; decision-saving operations have no
    // editable execution owner and retain their independent admission rules.
    /// Read-only UI identity; navigation and metadata inspection never create an editing copy.
    public var presentationEditingOriginalID: UUID? { editingOriginalID }
    public var presentationCopySourceID: UUID? { editingCopies.first(where: { $0.value == rootGraph?.id })?.key }
    var editingOriginalID: UUID?
    @ObservationIgnored var editingCopies: [UUID: UUID] = [:]
    private(set) var closed = false
    private(set) var closing = false
    @ObservationIgnored private var writeTail: Task<Void, Error>?
    // Internal fault injection at the actual history transaction, used only by CPU tests.
    @ObservationIgnored var beforeHistorySave: () throws -> Void = {}
    @ObservationIgnored var beforeCollectionRequestCommit: () async throws -> Void = {}
    @ObservationIgnored var beforeContainerDecisionCommit: () async throws -> Void = {}
    @ObservationIgnored var batchSeedSource: () -> UInt64 = { UInt64.random(in: UInt64.min...UInt64.max) }
    // Controlled suspension/failure at the real asset-to-graph handoff in CPU tests.
    @ObservationIgnored var afterTextPublication: () async throws -> Void = {}
    @ObservationIgnored public var onChange: @MainActor () async -> Void = {}

    @ObservationIgnored public var creationText: @MainActor (String, String) -> String = { _, fallback in fallback }

    public init(services: WorkflowServices, registry: WorkflowRegistry = .standard) {
        self.services = services; self.registry = registry
        services.progress = { [weak self] in self?.progressMessage = $0 }
        services.progressEvent = { [weak self] in self?.setProgress($0) }
        services.languagePreviewChanged = { [weak self] stepID, text in
            guard let self, self.isRunning, self.activeRunID != nil, !self.closed, !self.closing else { return }
            if text.isEmpty { self.presentedLanguageResult = nil; self.presentedLanguageRunID = self.activeRunID; self.presentedLanguageStepID = stepID }
            self.streamingStepID = text.isEmpty ? nil : stepID
            self.streamingText = text
        }
        services.languageContentChanged = { [weak self] stepID, content in
            guard let self, self.isRunning, let runID = self.activeRunID else { return }
            self.presentedLanguageResult = content; self.presentedLanguageRunID = runID; self.presentedLanguageStepID = stepID
        }
        services.candidatesChanged = { [weak self] stepID, items in
            guard let self, let executor = self.activeExecutor else { throw DIssue(code: "workflow.issue.imageProgressOwnerMissing") }
            do { try await executor.updateCandidates(stepID: stepID, candidates: items) }
            catch { throw WorkflowSaveFailure(cause: error) }
        }
    }
    public func load() async {
        do {
            let state = try await services.store.workflowState()
            readOnlyReason = state.readOnlyReason; readOnlyCode = state.readOnlyCode; readOnlyArguments = state.readOnlyArguments
            guard let archive = state.archive else { return }
            graphs = archive.graphs; runs = archive.runs; tools = archive.tools ?? []; batchStages = archive.batchStages ?? []; containerSubmissions = archive.containerSubmissions ?? []; collectionRequests = archive.collectionRequests ?? []
            savedContentGeneration = contentGeneration
            let batchRunIDs = Set(batchStages.flatMap(\.attempts).map(\.runID))
            for ri in runs.indices where batchRunIDs.contains(runs[ri].id) {
                guard var cp = runs[ri].planCheckpoint, cp.state == .saving,
                      cp.records.contains(where: { $0.step.status == .saving && $0.step.node.control == nil }) else { continue }
                // In-memory unpublished bytes cannot be reconstructed after a process exit.
                // Preserve partial evidence and require a newly authorized attempt.
                cp.state = .interrupted; cp.error = "上次未发布的结果不可恢复；原记录保留，未重新计算。"; cp.errorCode = "workflow.failure.unpublishedResultInterrupted"
                for ci in cp.records.indices where cp.records[ci].step.status == .saving {
                    cp.records[ci].step.status = .interrupted; cp.records[ci].step.error = cp.error; cp.records[ci].step.errorCode = cp.errorCode; cp.records[ci].step.errorArguments = cp.errorArguments
                }
                capture(cp, runIndex: ri)
            }
            for si in batchStages.indices {
                var stage = batchStages[si]
                if stage.state == .running { stage.state = .paused }
                for ai in stage.attempts.indices where [.dispatched, .savingBlocked].contains(stage.attempts[ai].state) {
                    guard let run = runs.first(where: { $0.id == stage.attempts[ai].runID }) else { continue }
                    let state = batchAttemptState(run)
                    stage.attempts[ai].state = state == .queued ? .interrupted : state
                }
                if stage.attempts.contains(where: { $0.state == .savingBlocked }), stage.state != .cancelled { stage.state = .savingBlocked }
                else if !stage.attempts.contains(where: { [.queued, .dispatched, .interrupted].contains($0.state) }), stage.state != .cancelled { stage.state = .finished }
                // Cold reads stay saved; actual interruption reconciliation is still an edit.
                if stage != batchStages[si] { batchStages[si] = stage }
            }
            await refreshAssets()
            // Interrupted processes are never silently restarted. Waiting decisions remain valid.
            let unstartedBatchRuns = Set(batchStages.flatMap(\.attempts).filter { $0.state == .queued }.map(\.runID))
            for i in runs.indices where [.running, .queued, .cancelling].contains(runs[i].status) && !unstartedBatchRuns.contains(runs[i].id) {
                runs[i].status = .interrupted
                if var checkpoint = runs[i].planCheckpoint {
                    checkpoint.state = .interrupted
                    for j in checkpoint.records.indices where [.running, .queued, .cancelling].contains(checkpoint.records[j].step.status) {
                        checkpoint.records[j].step.status = .interrupted
                        checkpoint.records[j].step.error = "上次进程已停止；未自动重新计算。"
                        checkpoint.records[j].step.errorCode = "workflow.failure.previousProcessStopped"
                    }
                    runs[i].planCheckpoint = checkpoint
                }
                for j in runs[i].steps.indices where [.running, .queued, .cancelling].contains(runs[i].steps[j].status) {
                    runs[i].steps[j].status = .interrupted
                    runs[i].steps[j].error = "上次进程已停止；未自动重新计算。"
                        runs[i].steps[j].errorCode = "workflow.failure.previousProcessStopped"
                }
            }
            selectedGraphID = graphs.first?.id; selectedNodeID = graph?.nodes.first?.id
        } catch { readOnlyReason = error.localizedDescription; readOnlyCode = DIssue.presentation(for: error)?.code; readOnlyArguments = DIssue.presentation(for: error)?.arguments; reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.readOnly.loadFailed")) }
    }
    var hasUnwrittenChanges: Bool { readOnlyReason == nil && contentGeneration != savedContentGeneration }

    public func prepareForClose(discardEdits: Bool = false) async throws {
        guard !isRunning, !toolPublicationBusy, !collectionWriting, !collectingAssets, !copyingCollection, !services.hasPendingSaves else { throw DIssue(code: "workflow.issue.cancelOrRecoverSave") }
        closing = true
        do { if readOnlyReason == nil && !discardEdits { try await persist() } }
        catch { closing = false; throw error }
    }
    public func cancelClosing() { closing = false }
    public func deactivateAfterClose() { closed = true; closing = false }
    public func close() async throws { try await prepareForClose(); deactivateAfterClose() }
    public private(set) var destinationVersion = UUID()
    public func setDestination(_ url: URL, verifiedIdentity: String? = nil) {
        guard !isRunning && !isSaving else { return }
        if let verifiedIdentity { services.bindDestination(url, identity: verifiedIdentity) }
        else { services.destination = url }
        destinationDescription = url.lastPathComponent
        destinationVersion = UUID()
    }
    func savedDestinationChanged() { destinationVersion = UUID() }
    func clearDestination() {
        services.destination = nil
        destinationDescription = ""
        destinationVersion = UUID()
    }
    public func preview(_ ref: WorkflowAssetReference) async throws -> Data {
        if ref.kind == .text { return Data(try await services.store.workflowText(ref).utf8) }
        return try await services.store.workflowData(ref)
    }
    public func metadata(_ ref: WorkflowAssetReference) async throws -> String {
        let state = try await services.store.workflowState()
        guard let record = state.archive?.assets.first(where: { $0.reference == ref }) else { throw DIssue(code: "workflow.issue.sourceRecordMissing") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(record), as: UTF8.self)
    }
    public func libraryKind(of asset: ProjectAsset) -> WorkflowDataKind? { WorkflowMediaFormat.descriptor(asset.mediaType)?.kind }
    /// File operations may publish assets outside this controller. Keep the live graph and edit state intact.
    public func refreshAvailableAssets(instanceID: UUID) async {
        guard !closed, projectInstanceID == instanceID else { return }
        let snapshot = await services.store.snapshot()
        guard !closed, projectInstanceID == instanceID,
              snapshot.effectiveInstanceID == instanceID,
              snapshot.id == projectID else { return }
        availableAssets = snapshot.assets.filter { WorkflowMediaFormat.descriptor($0.mediaType) != nil }
    }
    public func saveAssetAnnotations(expected: ProjectAssetEditBaseline, name: String?, note: String?, isFavorite: Bool?) async throws {
        guard canEditLibraryMetadata, projectID == expected.projectID, projectInstanceID == expected.instanceID else {
            throw DIssue(code: "workflow.issue.artworkInstanceChanged")
        }
        _ = try await services.store.updateAsset(id: expected.assetID, name: name, note: note, isFavorite: isFavorite, expected: expected)
        guard !closed, projectInstanceID == expected.instanceID else { throw DIssue(code: "workflow.issue.annotationSavedOriginal") }
        await refreshAvailableAssets(instanceID: expected.instanceID); await onChange()
    }

    func refreshAssets() async {
        let snapshot = await services.store.snapshot()
        projectID = snapshot.id
        projectInstanceID = snapshot.effectiveInstanceID
        availableAssets = snapshot.assets.filter { WorkflowMediaFormat.descriptor($0.mediaType) != nil }
        assetReferences = [:]
        do {
            let state = try await services.store.workflowState()
            if let reason = state.readOnlyReason { reportIssue(.init(reason, code: state.readOnlyCode, arguments: state.readOnlyArguments ?? [:])); return }
            if let archive = state.archive {
                assetCollection = archive.assetCollection
                assetReferences = Dictionary(archive.assets.map { ($0.reference.assetID, $0.reference) }, uniquingKeysWith: { _, last in last })
            }
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    /// First visit captures legacy visibility once. No graph, run or asset bytes are rewritten.
    public func initializeAssetCollection() async {
        guard !closed, !closing, readOnlyReason == nil, !collectionWriting else { return }
        collectionWriting = true; defer { collectionWriting = false }
        do { assetCollection = try await services.store.initializeAssetCollection(); await refreshAssets() }
        catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public var assetLibraryOwner: WorkflowAssetLibraryOwner? {
        guard let projectID, let projectInstanceID else { return nil }
        return .init(projectID: projectID, instanceID: projectInstanceID)
    }
    public func isCollected(_ source: WorkflowLibrarySource) -> Bool {
        guard let assetCollection else { return false }
        if case .asset(let reference) = source, let asset = availableAssets.first(where: { $0.id == reference.assetID }) {
            return assetCollection.contains(asset: asset)
        }
        return assetCollection.contains(source)
    }
    public typealias CollectionTarget = WorkflowCollection.CollectionTarget
    public typealias CollectionReceipt = WorkflowCollection.CollectionReceipt
    var copyingCollection = false

    public func bindExistingAsset(_ id: UUID, nodeID: UUID) async {
        guard canEditCanvas else { return }
        guard let target = assetBindingTarget(nodeID: nodeID) else { return }
        do {
            let ref = try await services.store.pinWorkflowAsset(id)
            guard canEditCanvas, isCurrent(target) else { throw DIssue(code: "workflow.issue.inputNodeChanged") }
            attach(ref, nodeID: nodeID)
            guard graph?.nodes.first(where: { $0.id == nodeID })?.assetReference == ref else { throw DIssue(code: "workflow.issue.assetSavedEditCopyRequired") }
            try await persist()
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func assetBindingTarget(nodeID: UUID) -> WorkflowAssetBindingTarget? {
        guard !closed, !closing, readOnlyReason == nil, let root = rootGraph,
              let node = graph?.nodes.first(where: { $0.id == nodeID }),
              registry.operation(node.operationID)?.definition.interaction == .assetInput else { return nil }
        guard let projectInstanceID else { return nil }
        return .init(instanceID: projectInstanceID, graphID: root.id, revision: root.revision, path: bodyPath, node: node)
    }
    public func isCurrent(_ target: WorkflowAssetBindingTarget) -> Bool {
        !closed && !closing && readOnlyReason == nil && projectInstanceID == target.instanceID && rootGraph?.id == target.graphID &&
        rootGraph?.revision == target.revision && bodyPath == target.path &&
        graph?.nodes.first(where: { $0.id == target.node.id }) == target.node
    }
    public func bindRecordedAsset(_ id: UUID, target: WorkflowAssetBindingTarget) async {
        guard canEditCanvas, isCurrent(target) else {
            reportIssue(.init("录音已保存，但原输入位置已改变或当前不可编辑；请从项目素材中重新选择。", code: "workflow.controller.recordingTargetChanged"))
            if !closed, !closing { await refreshAvailableAssets(instanceID: target.instanceID); await onChange() }
            return
        }
        do {
            let ref = try await services.store.pinWorkflowAsset(id)
            guard canEditCanvas, isCurrent(target), ref.kind == .audio else { throw DIssue(code: "workflow.issue.recordingInputChanged") }
            attach(ref, nodeID: target.node.id)
            guard graph?.nodes.first(where: { $0.id == target.node.id })?.assetReference == ref else { throw DIssue(code: "workflow.issue.recordingUnbound") }
            try await persist(); await onChange()
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func toggleCollapsed(_ id: UUID) {
        edit({ g in if let i = g.layout.firstIndex(where: { $0.nodeID == id }) { g.layout[i].collapsed.toggle() } }, changesConfiguration: false)
    }

    public func editReviewText(stepID: UUID, text: String) {
        // Editing a waiting draft is safe during another run: execute() never
        // consumes an undecided waiting step, and acceptance still requires idle.
        guard !closed, !closing, readOnlyReason == nil,
              let ri = runs.firstIndex(where: { $0.steps.contains { $0.id == stepID } || $0.planCheckpoint?.records.contains { $0.id == stepID } == true }),
              let step = runs[ri].planCheckpoint?.records.first(where: { $0.id == stepID })?.step ?? runs[ri].steps.first(where: { $0.id == stepID }),
              belongsToSelectedWorkflow(runs[ri]),
              registry.operation(step.node.operationID)?.definition.interaction == .textReview,
              step.status == .waiting, step.decision == nil else { return }
        do {
            try TextDraftDocument.validate(text)
            if let si = runs[ri].steps.firstIndex(where: { $0.id == stepID }) { runs[ri].steps[si].reviewTextDraft = text }
            if let ci = runs[ri].planCheckpoint?.records.firstIndex(where: { $0.step.id == stepID }) { runs[ri].planCheckpoint?.records[ci].step.reviewTextDraft = text }
        } catch { reportIssue(.init("确认草稿未改变：\(error.localizedDescription)", code: "workflow.controller.confirmDraftUnchanged", arguments: DIssue.causeArguments(for: error))) }
    }

    @discardableResult
    func edit(_ action: (inout WorkflowGraph) throws -> Void, changesConfiguration: Bool = true) -> Bool {
        guard canEditCanvas, let selectedIndex = graphs.firstIndex(where: { $0.id == selectedGraphID }) else { return false }
        do {
            let before = editSnapshot
            let originalID = graphs[selectedIndex].id
            let forksOriginal = isRunning && editingOriginalID == originalID
            let path = bodyPath, selection = selectedNodeIDs
            if forksOriginal, let copyID = editingCopies[originalID],
               let copy = graphs.first(where: { $0.id == copyID }) {
                // An action captured from the original must never overwrite an
                // existing draft. Open it explicitly; the user can retry there.
                selectedGraphID = copy.id
                if (try? WorkflowGraphEditing.body(in: copy, path: path)) != nil { bodyPath = path }
                selectedNodeIDs = selection.intersection(Set(graph?.nodes.map(\.id) ?? []))
                if graph?.nodes.contains(where: { $0.id == selectedNodeID }) != true { selectedNodeID = nil }
                reportIssue(.init("此运行已有编辑副本，已打开；请在副本中重试修改。", code: "workflow.controller.existingEditCopy"))
                return false
            }
            let index = selectedIndex
            let body = try WorkflowGraphEditing.body(in: graphs[index], path: path)
            var value = body
            try action(&value)
            guard value != body else { return false }
            if changesConfiguration { value.revision = UUID() }
            try registry.validate(value, tools: tools)
            var replacement = try WorkflowGraphEditing.replacingBody(in: graphs[index], path: path, with: value)
            undoStack.append(before); if undoStack.count > 100 { undoStack.removeFirst() }; redoStack = []
            if forksOriginal {
                replacement.id = UUID(); replacement.revision = UUID()
                replacement.name = creationText("workflow.graph.editableCopyTitle", "{title} · 编辑副本")
                    .replacingOccurrences(of: "{title}", with: replacement.name)
                editingCopies[originalID] = replacement.id
                graphs.append(replacement)
            } else { graphs[index] = replacement }
            if forksOriginal {
                selectedGraphID = replacement.id; bodyPath = path
                selectedNodeIDs = selection.intersection(Set(value.nodes.map(\.id)))
                setProgress(.init("editingCopy"))
            }
            errorMessage = nil
            return true
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")); return false }
    }

    private func historyPreservesOriginal(_ candidate: EditSnapshot) -> Bool {
        guard isRunning, let id = editingOriginalID else { return true }
        let original = graphs.filter { $0.id == id }, proposed = candidate.graphs.filter { $0.id == id }
        return original.count == 1 && proposed == original
    }
    private func applyHistory(_ snapshot: EditSnapshot) {
        let value = snapshot.graphs
        // Published runs keep their immutable definitions even when an edit is undone.
        let retained = WorkflowToolRegistration.referencedTools(in: value + runs.map(\.graph), tools: tools)
        tools = snapshot.tools + retained.filter { tool in !snapshot.tools.contains { $0.id == tool.id && $0.version == tool.version } }
        let previous = selectedGraphID, path = bodyPath
        graphs = value
        if let original = editingOriginalID, previous == original, let copy = editingCopies[original], value.contains(where: { $0.id == copy }) {
            selectedGraphID = copy
        } else if !value.contains(where: { $0.id == previous }) {
            selectedGraphID = value.first(where: { $0.id == editingOriginalID })?.id ?? value.first?.id
        }
        if let rootGraph, (try? WorkflowGraphEditing.body(in: rootGraph, path: path)) != nil { bodyPath = path } else { bodyPath = [] }
        if graph?.nodes.contains(where: { $0.id == selectedNodeID }) != true { selectedNodeID = nil }
        selectedNodeIDs.formIntersection(Set(graph?.nodes.map(\.id) ?? []))
    }
    func editingRootID(for run: WorkflowRun) -> UUID? {
        var current = run, seen: Set<UUID> = []
        while let parent = current.scope?.originCall?.address.runID {
            guard seen.insert(current.id).inserted, let value = runs.first(where: { $0.id == parent }) else { return nil }
            current = value
        }
        return graphs.contains(where: { $0.id == current.graph.id }) ? current.graph.id : nil
    }
    public func openBody(nodeID: UUID, slot: String) {
        // Navigation does not edit the frozen run or create an editing copy.
        // Actual changes still pass through edit's original/copy ownership checks.
        guard !closed, !closing, !externalOperationBusy(), let rootGraph else { return }
        do {
            let path = bodyPath + [.init(nodeID: nodeID, slot: slot)]
            let body = try WorkflowGraphEditing.body(in: rootGraph, path: path)
            bodyPath = path; selectedNodeID = body.nodes.first?.id; selectedNodeIDs = []
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func closeBody() {
        guard !closed, !closing, !externalOperationBusy(), let rootGraph,
              (try? WorkflowGraphEditing.body(in: rootGraph, path: bodyPath)) != nil,
              let location = bodyPath.last else { return }
        bodyPath.removeLast(); selectedNodeID = location.nodeID; selectedNodeIDs = []
    }
    public func updateNode(_ node: WorkflowNode, in graphID: UUID) {
        guard graph?.id == graphID else { reportIssue(.init("编辑目标已切换。", code: "workflow.controller.editTargetChanged")); return }
        edit { graph in
            guard let index = graph.nodes.firstIndex(where: { $0.id == node.id }), graph.nodes[index].operationID == node.operationID else {
                throw DIssue(code: "workflow.issue.editingNodeChanged")
            }
            graph.nodes[index] = node
        }
    }
    public func updateInterface(_ interface: WorkflowGraphInterface?, in graphID: UUID) {
        guard graph?.id == graphID else { return }
        edit { $0.interface = interface }
    }
    public func extractSelection(name: String, inputs: [WorkflowToolInputBinding], outputs: [WorkflowNamedOutput], expectedGraphID: UUID, expectedRevision: UUID) {
        guard canEditCanvas, !isRunning, !toolPublicationBusy, let graph,
              graph.id == expectedGraphID, graph.revision == expectedRevision else { reportIssue(.init("封装期间原图已改变；请重新检查边界。", code: "workflow.controller.encapsulationGraphChanged")); return }
        do {
            let result = try WorkflowToolEditing.extract(graph, selected: selectedNodeIDs, name: name, inputs: inputs, outputs: outputs, tools: tools, registry: registry)
            let oldTools = tools; let before = editSnapshot; tools.append(result.tool)
            edit { $0 = result.graph }
            if self.graph?.nodes.contains(where: { $0.id == result.invocationID }) != true { tools = oldTools; return }
            if !undoStack.isEmpty { undoStack[undoStack.count - 1] = before }
            selectedNodeID = result.invocationID; selectedNodeIDs = []
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func publishSelection(name: String, registration: WorkflowToolRegistration,
                                 inputs: [WorkflowToolInputBinding], outputs: [WorkflowNamedOutput],
                                 expectedSelection: Set<UUID>, expectedGraphID: UUID, expectedRevision: UUID) async throws {
        let (body, root, index) = try toolPublicationContext(expectedSelection: expectedSelection,
            expectedGraphID: expectedGraphID, expectedRevision: expectedRevision)
        let result = try WorkflowToolEditing.extract(body, selected: expectedSelection, name: name,
            inputs: inputs, outputs: outputs, tools: tools, registry: registry, registration: registration)
        let path = bodyPath
        var next = graphs
        next[index] = try WorkflowGraphEditing.replacingBody(in: root, path: path, with: result.graph)
        try await commitToolPublication(graphs: next, tools: tools + [result.tool])
        if selectedGraphID == root.id, bodyPath == path { selectedNodeID = result.invocationID; selectedNodeIDs = [] }
        errorMessage = nil; setProgress(.init("toolSaved"))
        await onChange()
    }

    /// Read-only admission is shared by the command and its reentrant-save check.
    func toolPublicationContext(expectedSelection: Set<UUID>, expectedGraphID: UUID,
                                expectedRevision: UUID) throws -> (WorkflowGraph, WorkflowGraph, Int) {
        guard !isSaving else {
            throw DIssue("The workflow is being saved.", code: "workflow.language.tools.saving")
        }
        guard canEditCanvas, !isRunning, !hasPendingSaves else {
            throw DIssue("The current workflow cannot be edited.", code: "workflow.language.tools.notEditable")
        }
        guard let body = graph,
              body.id == expectedGraphID, body.revision == expectedRevision, selectedNodeIDs == expectedSelection,
              let root = rootGraph,
              let index = graphs.firstIndex(where: { $0.id == root.id }) else {
            throw DIssue("The selected nodes or workflow have changed.", code: "workflow.language.tools.selectionChanged")
        }
        return (body, root, index)
    }

    private func commitToolPublication(graphs next: [WorkflowGraph], tools nextTools: [WorkflowToolDefinition]) async throws {
        let before = editSnapshot, capturedRuns = runs, batches = batchStages
        toolPublicationBusy = true; isSaving = true
        defer { toolPublicationBusy = false; isSaving = false }
        if let writeTail { try await writeTail.value }
        let state = try await services.store.workflowState()
        guard let archive = state.archive else { throw DIssue(state.readOnlyReason ?? "项目只读。", code: state.readOnlyCode ?? "workflow.readOnly.project", arguments: state.readOnlyArguments ?? [:]) }
        try beforeHistorySave()
        _ = try await services.store.saveWorkflow(graphs: next, runs: capturedRuns,
            expectedRevision: archive.revision, tools: nextTools, batchStages: batches.isEmpty ? nil : batches)
        undoStack.append(before); if undoStack.count > 100 { undoStack.removeFirst() }; redoStack = []
        tools = nextTools; graphs = next
        if runs == capturedRuns && batchStages == batches { savedContentGeneration = contentGeneration }
    }

    public func publishGraphTool(name: String, registration: WorkflowToolRegistration,
                                 expectedGraphID: UUID, expectedRevision: UUID) async throws {
        guard canEditCanvas, !isRunning, !isSaving, !hasPendingSaves, let current = graph,
              current.id == expectedGraphID, current.revision == expectedRevision,
              let interface = current.interface, !interface.outputs.isEmpty else { throw DIssue(code: "workflow.issue.interfaceChangedDraftKept") }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 256 else { throw DIssue(code: "workflow.language.tools.invalidName") }
        try registration.validate(interface: interface)
        var body = current; body.toolSource = nil
        var tool = WorkflowToolDefinition(name: title, graph: body, registration: registration)
        if let source = current.toolSource {
            guard let original = tools.first(where: { $0.id == source.id && $0.version == source.version }),
                  try WorkflowPlanCompiler.digest(original) == source.digest else { throw DIssue(code: "workflow.issue.toolVersionChanged") }
            let latest = tools.filter { $0.id == source.id }.map(\.version).max() ?? source.version
            guard latest < 1_000_000 else { throw DIssue(code: "workflow.issue.toolVersionBudget") }
            tool.id = source.id; tool.version = latest + 1
        }
        _ = try WorkflowPlanCompiler(registry: registry).compile(body, tools: tools + [tool])
        try await commitToolPublication(graphs: graphs, tools: tools + [tool])
        errorMessage = nil; setProgress(.init("toolVersionSaved")); await onChange()
    }

    public func addTool(_ tool: WorkflowToolDefinition, x: Double = 160, y: Double = 160) {
        guard canEditCanvas, x.isFinite, y.isFinite,
              let definition = registry.operation("d.control.invoke")?.definition else { return }
        do {
            guard tools.contains(tool), let interface = tool.graph.interface else { throw DIssue(code: "workflow.issue.toolVersionMissing") }
            var node = makeNewNode(definition); node.title = tool.name
            node.control = .invoke(.init(id: tool.id, version: tool.version, digest: try WorkflowPlanCompiler.digest(tool)))
            node.dataConfiguration = .init(fields: interface.inputs)
            let createdGraph = graph == nil
            if createdGraph { addBlankGraph() }
            edit { $0.nodes.append(node); $0.layout.append(.init(nodeID: node.id, x: x, y: y)) }
            if graph?.nodes.contains(where: { $0.id == node.id }) == true {
                if createdGraph { _ = undoStack.popLast() }
                selectedNodeID = node.id
            }
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func openToolCopy(_ reference: WorkflowToolReference, suffix: String? = nil) {
        guard canEditCanvas, !isRunning, !toolPublicationBusy,
              let tool = tools.first(where: { $0.id == reference.id && $0.version == reference.version }) else { return }
        do {
            guard try WorkflowPlanCompiler.digest(tool) == reference.digest else { throw DIssue(code: "workflow.issue.toolReferenceMismatch") }
            let suffix = suffix ?? creationText("workflow.language.tools.copySuffix", "· Editable copy")
            var draft = WorkflowToolEditing.editableCopy(of: tool, suffix: suffix); draft.toolSource = reference
            undoStack.append(editSnapshot); redoStack = []; graphs.append(draft); selectedGraphID = draft.id; selectedNodeID = draft.nodes.first?.id
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func saveGraphAsTool(name: String) {
        guard canEditCanvas, !isRunning, !toolPublicationBusy, let graph else { return }
        do {
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.utf8.count <= 256, !tools.contains(where: { $0.name == title }), graph.interface?.outputs.isEmpty == false else { throw DIssue(code: "workflow.issue.toolNameOutputRequired") }
            let tool = WorkflowToolDefinition(name: title, graph: graph)
            _ = try WorkflowPlanCompiler(registry: registry).compile(graph, tools: tools + [tool])
            undoStack.append(editSnapshot); redoStack = []; tools.append(tool); setProgress(.init("toolAdded"))
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func addBlankGraph(name: String? = nil) {
        guard canEditCanvas else { return }
        let next = WorkflowGraph(name: name ?? creationText("workspace.blankFlow", "New workflow"))
        undoStack.append(editSnapshot); redoStack = []; graphs.append(next)
        selectedGraphID = next.id; selectedNodeID = nil
    }
    private func makeNewNode(_ definition: WorkflowOperationDefinition) -> WorkflowNode {
        var node = definition.makeNode { key, fallback in creationText(key, fallback) }
        node.title = creationText("workflow.operation." + definition.id + ".title", definition.title)
        return node
    }
    public func addNode(operationID: String, modelID: String? = nil, x: Double? = nil, y: Double? = nil) {
        guard canEditCanvas else { return }
        guard !registry.isInternalOnly(operationID), let op = registry.operation(operationID) else { reportIssue(.init("未知操作。", code: "workflow.validation.unknownOperation")); return }
        guard WorkflowModelRoutes.offersOperation(operationID),
              WorkbenchModelAvailability.offers(configurationIdentity: modelID ?? "") else {
            reportIssue(.init("This model is unavailable.", code: "model.availability.notInThisVersion")); return
        }
        if let modelID {
            guard let kind = op.definition.modelKind,
                  WorkflowModelRoutes.permitsSelection(operationID: operationID, modelID: modelID),
                  modelChoices.contains(where: { $0.id == modelID && $0.kind == kind })
                    || WorkflowModelRoutes.draftChoice(operationID: operationID, modelID: modelID)?.kind == kind else {
                reportIssue(.init("此模型身份与操作不匹配，且不是受支持的目录草稿。", code: "workflow.node.prepare.identityMismatch")); return
            }
        }
        guard x?.isFinite != false, y?.isFinite != false else { return }
        let createdGraph = graph == nil
        if createdGraph { addBlankGraph() }
        var node = makeNewNode(op.definition)
        if WorkflowModelRoutes.isLanguage(operationID) { node.dataConfiguration = .init(schema: .text) }
        if let modelID { registry.setInitialModel(modelID, on: &node) }
        if operationID == WorkflowModelRoutes.qwen35 || operationID == "d.model.language",
           let entries = try? ModelCatalog.entries() {
            let manual = node.parameters["modelID"]?.string ?? ""
            let identity = manual.isEmpty ? services.selection(for: node)?.identity : manual
            // An unbound draft uses Q4 only as a size estimate, never as a binding.
            if let entry = entries.first(where: {
                $0.workflowProfileID == WorkflowModelRoutes.qwen35 &&
                (identity?.isEmpty != false ? (operationID == WorkflowModelRoutes.qwen35 && $0.id == "qwen35-9b-q4") :
                    $0.workflowIdentity == identity)
            }) {
                let weights = entry.files.filter { $0.path.hasSuffix(".safetensors") }.reduce(UInt64(0)) { $0 + $1.size }
                let limits = WorkflowLanguageOperations.new9BLimits(weights: weights, budget: services.nodeBudgetBytes,
                    calibratedText: entry.revision == "8b2b98c00a6b4d291155e4890773ca8f769aee53" && weights == 5_950_221_072)
                node.parameters["maximumPromptTokens"] = .integer(limits.input)
                node.parameters["maximumOutputTokens"] = .integer(limits.output)
            }
        }
        edit { graph in
            graph.nodes.append(node)
            graph.layout.append(.init(nodeID: node.id,
                x: x ?? (80 + Double(graph.nodes.count % 5) * 250),
                y: y ?? (100 + Double(graph.nodes.count / 5) * 210)))
        }
        if graph?.nodes.contains(where: { $0.id == node.id }) == true {
            // New graph plus its first node is one user insertion, not two undo steps.
            if createdGraph { _ = undoStack.popLast() }
            selectedNodeID = node.id
        }
    }

    /// Copy explicit settings and input snapshots; no runner is invoked by this command.
    private func insertFromQuick(_ target: WorkflowCanvasInsertionTarget,
                                 _ update: (inout WorkflowGraph) -> Void) throws -> Bool {
        guard isCurrent(target) else { return false }
        if target.rootID != nil { return edit(update) }
        var next = WorkflowGraph(name: creationText("workspace.blankFlow", "New workflow"))
        update(&next)
        try registry.validate(next, tools: tools)
        undoStack.append(editSnapshot); redoStack = []
        graphs.append(next); selectedGraphID = next.id
        return true
    }

    var canResolveCollectedRecipe: Bool { !isRunning && !copyingCollection && !collectionWriting }

    func appendRecipeGraph(_ value: WorkflowGraph) {
        undoStack.append(editSnapshot)
        redoStack = []
        graphs.append(value)
        selectedGraphID = value.id
        selectedNodeID = value.nodes.first?.id
    }

    public func insertQuickSettings(_ draft: QuickDraft, target: WorkflowCanvasInsertionTarget) async throws {
        if let issue = WorkflowDraftValidation.issue(draft) { throw issue }
        guard isCurrent(target) else { throw DIssue(code: "workflow.issue.workflowChangedNotAdded") }
        try registry.validate(draft.node)
        var model = draft.node; model.id = UUID()
        var inputs: [(WorkflowNode, String)] = []
        for (port, value) in draft.inputs.sorted(by: { $0.key < $1.key }) {
            guard let datum = value.datum, let definition = registry.operation("d.value.input")?.definition else {
                throw DIssue(code: "workflow.issue.inputRequiresSingleResult")
            }
            var node = makeNewNode(definition); node.title = port
            node.dataConfiguration = .init(value: datum)
            inputs.append((node, port))
        }
        guard try insertFromQuick(target, { graph in
            let top = graph.insertionY(left: inputs.isEmpty ? 280 : -60, right: 520, registry: registry, tools: tools)
            graph.nodes.append(model)
            graph.layout.append(.init(nodeID: model.id, x: 400, y: top))
            for (index, input) in inputs.enumerated() {
                graph.nodes.append(input.0)
                graph.layout.append(.init(nodeID: input.0.id, x: 60, y: top + Double(index) * 300))
                graph.connections.append(.init(sourceNode: input.0.id, targetNode: model.id, targetPort: input.1))
            }
        }) else { throw DIssue(code: "workflow.issue.settingsNotInserted") }
        selectedNodeID = model.id
        try await persist(); await onChange()
    }

    public func resolveLibraryDrop(_ items: [WorkflowLibraryDropItem], owner: WorkflowAssetLibraryOwner,
        target: WorkflowCanvasInsertionTarget? = nil) async throws -> [WorkflowLibrarySource] {
        guard assetLibraryOwner == owner, !items.isEmpty, items.count <= 64,
              target.map(isCurrent) ?? canEditLibraryMetadata else { throw DIssue("Drop destination changed.", code: "container.issue.targetChanged") }
        // All exact read tokens are checked before the first explicit registration.
        for item in items {
            if case .original(let token) = item {
                guard token.projectID == owner.projectID, token.instanceID == owner.instanceID else { throw DIssue("Original belongs to another project instance.", code: "container.issue.targetChanged") }
                _ = try await services.store.readOnlyAsset(token)
            }
        }
        var sources: [WorkflowLibrarySource] = []
        for item in items {
            guard assetLibraryOwner == owner, target.map(isCurrent) ?? canEditLibraryMetadata else { throw DIssue("Drop destination changed during verification.", code: "container.issue.targetChanged") }
            switch item {
            case .source(let source): sources.append(source)
            case .original(let token): sources.append(.asset(try await services.store.pinWorkflowAsset(token.assetID, expected: token)))
            }
        }
        guard assetLibraryOwner == owner, target.map(isCurrent) ?? canEditLibraryMetadata else { throw DIssue("Drop destination changed during registration.", code: "container.issue.targetChanged") }
        return sources
    }

    /// Reuse exact saved objects. The source and optional connection share one edit/Undo.
    public func insertLibrarySources(_ sources: [WorkflowLibrarySource], owner: WorkflowAssetLibraryOwner,
        target: WorkflowCanvasInsertionTarget, x: Double, y: Double, inputNode: UUID? = nil, inputPort: String? = nil) async throws {
        guard assetLibraryOwner == owner, isCurrent(target), !sources.isEmpty, sources.count <= 64, x.isFinite, y.isFinite,
              Set(sources.map(\.key)).count == sources.count else { throw DIssue("Asset drop target changed.", code: "container.issue.targetChanged") }
        let capturedRuns = runs
        let values = try WorkflowAssetContainer.sourceValues(sources, runs: capturedRuns)
        for value in values { for ref in WorkflowAssetContainer.references(in: value) { try await services.verifyAsset(ref) } }
        guard assetLibraryOwner == owner, isCurrent(target) else { throw DIssue("Asset drop target changed during validation.", code: "container.issue.targetChanged") }
        for source in sources { if case .runtime(let ref) = source { guard try ref.resolve(in: runs) == ref.resolve(in: capturedRuns) else { throw DIssue("Runtime source changed.", code: "container.issue.targetChanged") } } }
        let output = WorkflowAssetContainer.sourceOutput(sources, values: values)
        var source: WorkflowNode
        if sources.count == 1, case .asset(let ref) = sources[0] {
            guard let definition = registry.operation("d.asset.reference")?.definition else { throw DIssue("Asset reference operation is unavailable.", code: "container.issue.operationUnavailable") }
            source = makeNewNode(definition); source.assetReference = ref
        } else {
            guard let definition = registry.operation(WorkflowAssetContainer.sourceID)?.definition else { throw DIssue("Source container operation is unavailable.", code: "container.issue.operationUnavailable") }
            source = makeNewNode(definition); source.librarySources = sources
            source.parameters["kind"] = .text(output?.kind.rawValue ?? "mixed")
            source.dataConfiguration = .init(schema: output?.datum?.schema)
        }
        var connection: WorkflowConnection?
        if let inputNode, let inputPort {
            guard sources.count == 1, let output, let node = graph?.nodes.first(where: { $0.id == inputNode }),
                  graph?.connections.contains(where: { $0.targetNode == inputNode && $0.targetPort == inputPort }) == false else { throw DIssue("Drop one compatible asset onto an empty input.", code: "container.dropTarget") }
            let contract = try WorkflowInputContract(step: .init(node: node, inputs: []), portID: inputPort, tools: tools, registry: registry)
            let match = contract.compatibility(with: output)
            guard match.status == .direct else { throw DIssue(match.reason, code: "container.dropIncompatible") }
            connection = .init(sourceNode: source.id, targetNode: inputNode, targetPort: inputPort)
        } else if inputNode != nil || inputPort != nil { throw DIssue("Incomplete input drop target.", code: "container.issue.targetChanged") }
        if target.rootID == nil {
            guard connection == nil else { throw DIssue("Input destination disappeared.", code: "container.issue.targetChanged") }
            let next = WorkflowGraph(name: creationText("workspace.blankFlow", "New workflow"), nodes: [source], layout: [.init(nodeID: source.id, x: x, y: y)])
            try registry.validate(next, tools: tools)
            undoStack.append(editSnapshot); redoStack = []; graphs.append(next); selectedGraphID = next.id
        } else {
            guard edit({ graph in
                graph.nodes.append(source); graph.layout.append(.init(nodeID: source.id, x: x, y: y))
                if let connection { graph.connections.append(connection) }
            }) else { throw DIssue(errorMessage ?? "Cannot insert source container.", code: "container.issue.targetChanged") }
        }
        selectedNodeID = source.id
        do { try await persist(); await onChange() }
        catch { throw DIssue(error.localizedDescription, code: "container.issue.dropSavePending") }
    }
    public func addPreviewContainer(after nodeID: UUID, port: String, target: WorkflowCanvasInsertionTarget) throws {
        guard isCurrent(target), let graph, let source = graph.nodes.first(where: { $0.id == nodeID }),
              let output = registry.definition(for: source, tools: tools,
                inferred: registry.inferredContainerKinds(in: graph, tools: tools))?.outputs.first(where: { $0.id == port }),
              output.kinds.count == 1,
              let kind = output.kinds.first, kind != .receipt else { throw DIssue("Choose a concrete output for the preview container.", code: "workflow.validation.previewOutputRequired") }
        guard let definition = registry.operation(WorkflowAssetContainer.previewID)?.definition else { throw DIssue("Preview container operation is unavailable.", code: "workflow.validation.previewOperationUnavailable") }
        let preview = makeNewNode(definition)
        let origin = graph.layout.first { $0.nodeID == nodeID }
        guard edit({ graph in
            graph.nodes.append(preview); graph.layout.append(.init(nodeID: preview.id, x: (origin?.x ?? 100) + 420, y: origin?.y ?? 100))
            graph.connections.append(.init(sourceNode: nodeID, sourcePort: port, targetNode: preview.id))
        }) else { throw DIssue(errorMessage ?? "Cannot add preview container.", code: errorCode ?? "workflow.validation.previewOperationUnavailable", arguments: errorArguments ?? [:]) }
        selectedNodeID = preview.id
    }
    public func insertQuickResult(_ reference: WorkflowAssetReference, target: WorkflowCanvasInsertionTarget,
                                  x: Double = 80, y: Double? = nil, title: String? = nil) async throws {
        try Task.checkCancellation()
        guard x.isFinite, y?.isFinite != false, isCurrent(target), let definition = registry.operation("d.asset.reference")?.definition else { throw DIssue(code: "workflow.issue.targetWorkflowChanged") }
        _ = try await services.store.workflowData(reference)
        try Task.checkCancellation()
        guard isCurrent(target) else { throw DIssue(code: "workflow.issue.workflowChangedDuringRead") }
        var node = makeNewNode(definition); node.assetReference = reference
        if let title { node.title = title }
        _ = try insertFromQuick(target) { graph in
            // An in-flight asset read can outlive a drag or resize without a graph revision change.
            let half = WorkflowLayout.containerWidth(nil) / 2
            let top = y ?? graph.insertionY(left: x - half, right: x + half, registry: registry, tools: tools)
            graph.nodes.append(node)
            graph.layout.append(.init(nodeID: node.id, x: x, y: top))
        }
        guard graph?.nodes.contains(where: { $0.id == node.id }) == true else { throw DIssue(code: "workflow.issue.resultNodeNotInserted") }
        selectedNodeID = node.id
        try await persist(); await onChange()
    }

    /// A structured published result is a frozen value input, not a generator or hidden execution.
    public func insertQuickValue(_ value: WorkflowDatum, target: WorkflowCanvasInsertionTarget) async throws {
        try Task.checkCancellation()
        guard isCurrent(target), let definition = registry.operation("d.value.input")?.definition else { throw DIssue(code: "workflow.issue.targetWorkflowChanged") }
        try value.validate()
        for reference in value.assetReferences { _ = try await services.store.workflowData(reference) }
        try Task.checkCancellation()
        guard isCurrent(target) else { throw DIssue(code: "workflow.issue.workflowChangedDuringRead") }
        var node = makeNewNode(definition); node.dataConfiguration = .init(value: value)
        _ = try insertFromQuick(target) { graph in
            let top = graph.insertionY(left: -40, right: 200, registry: registry, tools: tools)
            graph.nodes.append(node)
            graph.layout.append(.init(nodeID: node.id, x: 80, y: top))
        }
        guard graph?.nodes.contains(where: { $0.id == node.id }) == true else { throw DIssue(code: "workflow.issue.resultNodeNotInserted") }
        selectedNodeID = node.id
        try await persist(); await onChange()
    }

    public func canvasInsertionTarget() -> WorkflowCanvasInsertionTarget? {
        guard canEditCanvas, let projectID, let projectInstanceID else { return nil }
        if graphs.isEmpty {
            return .init(projectID: projectID, instanceID: projectInstanceID, rootID: nil, revision: graphEditToken, bodyID: nil, path: [])
        }
        guard let rootGraph, let graph else { return nil }
        return .init(projectID: projectID, instanceID: projectInstanceID, rootID: rootGraph.id, revision: rootGraph.revision, bodyID: graph.id, path: bodyPath)
    }
    public func isCurrent(_ target: WorkflowCanvasInsertionTarget) -> Bool {
        guard canEditCanvas, projectID == target.projectID, projectInstanceID == target.instanceID else { return false }
        if target.rootID == nil {
            return graphs.isEmpty && target.bodyID == nil && target.path.isEmpty && graphEditToken == target.revision
        }
        return rootGraph?.id == target.rootID && rootGraph?.revision == target.revision &&
            graph?.id == target.bodyID && bodyPath == target.path
    }
    /// The UI captures the insertion scope synchronously before starting its Task.
    public func addAssetNode(projectID expectedProject: UUID, assetID: UUID, x: Double, y: Double,
                             target: WorkflowCanvasInsertionTarget) async {
        guard expectedProject == target.projectID, isCurrent(target),
              availableAssets.contains(where: { $0.id == assetID }), x.isFinite, y.isFinite else { return }
        do {
            let ref = try await services.store.pinWorkflowAsset(assetID)
            guard isCurrent(target) else { throw DIssue(code: "workflow.issue.workflowChangedDuringDrop") }
            try await insertQuickResult(ref, target: target, x: x, y: y,
                title: availableAssets.first(where: { $0.id == assetID })?.name)
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func bindLibraryAsset(projectID expectedProject: UUID, assetID: UUID, target: WorkflowAssetBindingTarget) async {
        guard canEditCanvas, projectID == expectedProject, isCurrent(target),
              availableAssets.contains(where: { $0.id == assetID }) else { return }
        do {
            let ref = try await services.store.pinWorkflowAsset(assetID)
            guard canEditCanvas, projectID == expectedProject, isCurrent(target) else {
                throw DIssue(code: "workflow.issue.assetInputChanged")
            }
            attach(ref, nodeID: target.node.id)
            guard graph?.nodes.first(where: { $0.id == target.node.id })?.assetReference == ref else { throw DIssue(code: "workflow.issue.assetSavedUnbound") }
            try await persist(); await onChange()
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    /// An explicit import publishes the chosen reference or copy in this project's existing Store.
    public func importLibraryFile(_ url: URL, mode: AssetImportMode = .copy) async {
        do { try await importLibraryFileReportingFailure(url, mode: mode) }
        catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    /// Shared commands must receive the failure, rather than reporting a successful
    /// import after this controller has only stored an error for its records panel.
    @discardableResult public func importLibraryFileReportingFailure(_ url: URL, mode: AssetImportMode = .copy) async throws -> WorkflowAssetReference {
        guard canEditCanvas else { throw DIssue(code: "workflow.issue.targetWorkflowChanged") }
        let saved = try await services.store.importWorkflowMediaFile(at: url, mode: mode)
        await refreshAssets(); await onChange()
        return saved.record.reference
    }
    /// Import and graph insertion have separate durability boundaries. A changed
    /// destination keeps the successfully imported asset, but never inserts into a new graph.
    @discardableResult
    public func importCanvasFile(_ url: URL, owner: WorkflowAssetLibraryOwner,
        target: WorkflowCanvasInsertionTarget, x: Double, y: Double,
        mode: AssetImportMode = .copy) async throws -> Bool {
        guard assetLibraryOwner == owner, isCurrent(target), url.isFileURL, x.isFinite, y.isFinite else {
            throw DIssue("Asset drop target changed.", code: "workflow.validation.assetDropTargetChanged")
        }
        let published = try await services.store.importWorkflowMediaFile(at: url, mode: mode)
        await refreshAssets(); await onChange()
        guard assetLibraryOwner == owner, isCurrent(target) else { return false }
        try await insertLibrarySources([.asset(published.record.reference)], owner: owner,
            target: target, x: x, y: y)
        return true
    }
    /// The card owns an explicit identity; selection may belong to another card.
    @discardableResult
    public func deleteNode(id: UUID, target: WorkflowCanvasInsertionTarget) -> Bool {
        guard isCurrent(target), graph?.nodes.contains(where: { $0.id == id }) == true else { return false }
        guard edit({ g in g.nodes.removeAll { $0.id == id }; g.connections.removeAll { $0.sourceNode == id || $0.targetNode == id }; g.layout.removeAll { $0.nodeID == id } }) else { return false }
        guard graph?.nodes.contains(where: { $0.id == id }) == false else { return false }
        if selectedNodeID == id { selectedNodeID = nil }
        selectedNodeIDs.remove(id)
        return true
    }
    public func copySelected() {
        guard canEditCanvas, var node = selectedNode, !registry.isInternalOnly(node.operationID) else { return }
        guard WorkflowModelRoutes.offersOperation(node.operationID),
              WorkbenchModelAvailability.offers(configurationIdentity: node.parameters["modelID"]?.string ?? "") else {
            reportIssue(.init("This model is unavailable.", code: "model.availability.notInThisVersion")); return
        }
        node.id = UUID()
        node.title = creationText("workflow.node.copyTitle", "{title} copy")
            .replacingOccurrences(of: "{title}", with: node.title)
        if edit({ g in g.nodes.append(node); g.layout.append(.init(nodeID: node.id, x: 100, y: 100)) }) { selectedNodeID = node.id }
    }
    public func resizeContainer(id: UUID, width: Double, height: Double, target: WorkflowCanvasInsertionTarget) {
        guard isCurrent(target), width.isFinite, height.isFinite,
              let node = graph?.nodes.first(where: { $0.id == id }), WorkflowAssetContainer.isContainer(node.operationID) else { return }
        edit({ graph in
            guard let index = graph.layout.firstIndex(where: { $0.nodeID == id }) else { return }
            let oldWidth = graph.layout[index].width ?? 360
            graph.layout[index].x += (min(1200, max(300, width)) - oldWidth) / 2
            graph.layout[index].width = min(1200, max(300, width))
            graph.layout[index].height = min(1000, max(280, height))
        }, changesConfiguration: false)
    }
    /// One layout gesture creates one undo entry; request revisions and outputs stay unchanged.
    public func moveNodes(_ positions: [WorkflowLayout], target: WorkflowCanvasInsertionTarget) {
        guard isCurrent(target), let graph, !positions.isEmpty,
              Set(positions.map(\.nodeID)).count == positions.count,
              positions.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
        let ids = Set(graph.nodes.map(\.id))
        guard positions.allSatisfy({ ids.contains($0.nodeID) }) else { return }
        edit({ g in
            for position in positions {
                if let index = g.layout.firstIndex(where: { $0.nodeID == position.nodeID }) { g.layout[index] = position }
                else { g.layout.append(position) }
            }
        }, changesConfiguration: false)
    }
    /// A read-only selection for one occurrence in a preflight. A tool can
    /// occur twice with identical node IDs, so the parent slots are required.
    public struct ScopedSelection: Equatable, Sendable {
        public let projectID: UUID?
        public let instanceID: UUID?
        public let rootID: UUID
        public let rootRevision: UUID
        public let graphID: UUID
        public let graphRevision: UUID
        public let path: [WorkflowBodyLocation]
        public let nodeID: UUID
        public let operationID: String
        public let resolution: WorkflowModelResolution
    }

    /// Read from the editable node. A frozen plan has already replaced empty fields
    /// with the run's identities and cannot tell a default from a manual selection.
    public func modelSelection(for node: WorkflowNode) -> WorkflowModelResolution? {
        guard let kind = registry.operation(node.operationID)?.definition.modelKind else { return nil }
        guard let raw = node.parameters["modelID"]?.string else {
            return .init(identity: nil, installation: nil, source: .unresolved, blocker: .unsupported)
        }
        if let selection = services.selection(for: node) { return selection }
        // Legacy sessions expose only a per-kind default, with no installation index.
        let id = raw.isEmpty ? WorkflowPlanBinding.identity(for: node.operationID, kind: kind,
            defaults: services.capturedModelDefaults()) : raw
        guard let id, !id.isEmpty else {
            return .init(identity: nil, installation: nil, source: .unresolved, blocker: .notInstalled)
        }
        let supplied = WorkbenchModelAvailability.offers(configurationIdentity: id)
        let allowed = WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: id)
        return .init(identity: id, installation: nil, source: raw.isEmpty ? .project : .manual,
                     blocker: supplied ? (allowed ? nil : .unsupported) : .withdrawn)
    }

    func frozenModelIssue(_ node: WorkflowNode, owner: UUID) -> DIssue? {
        guard let choice = modelSelection(for: node) else { return nil }
        if let code = choice.blockerCode {
            return DIssue("Model selection required", nodeID: owner, code: code)
        }
        guard let id = choice.identity, !id.isEmpty, id == node.parameters["modelID"]?.string else {
            return DIssue("Model identity mismatch", nodeID: owner, code: "workflow.issue.modelIdentityMismatch")
        }
        return nil
    }

    public func modelSelections(in plan: WorkflowPlan) -> [ScopedSelection] {
        var result = [ScopedSelection]()
        func visit(_ body: WorkflowPlan, path: [WorkflowBodyLocation]) {
            for step in body.steps {
                let node = step.node
                if let value = modelSelection(for: node) {
                    result.append(.init(projectID: projectID, instanceID: projectInstanceID,
                        rootID: plan.graphID, rootRevision: plan.graphRevision,
                        graphID: body.graphID, graphRevision: body.graphRevision, path: path,
                        nodeID: node.id, operationID: node.operationID, resolution: value))
                }
                func child(_ target: WorkflowPlan, _ slot: String) {
                    visit(target, path: path + [.init(nodeID: node.id, slot: slot)])
                }
                switch step.kind {
                case .call: break
                case .map(let inner, _), .loop(let inner, _, _, _), .invoke(_, let inner):
                    child(inner, "body")
                case .branch(_, let yes, let no):
                    child(yes, "then")
                    child(no, "otherwise")
                }
            }
        }
        visit(plan, path: [])
        return result
    }

    public func modelSelectionTarget(nodeID: UUID? = nil) -> WorkflowModelSelectionTarget? {
        guard let scope = canvasInsertionTarget(), let graph else { return nil }
        let candidate = nodeID == nil ? selectedNode : graph.nodes.first { $0.id == nodeID }
        guard let node = candidate, let kind = registry.operation(node.operationID)?.definition.modelKind,
              let previous = node.parameters["modelID"]?.string else { return nil }
        return .init(graphID: graph.id, nodeID: node.id, operationID: node.operationID, kind: kind,
                     previousIdentity: previous, scope: scope, editToken: graphEditToken,
                     canFollowDefault: !previous.isEmpty && node.selectedFromDefault == true)
    }
    public func isCurrent(_ target: WorkflowModelSelectionTarget) -> Bool {
        modelSelectionTarget(nodeID: target.nodeID) == target
    }
    // Starting a run does not change the identity of the selected node.
    // Do not permit a pending replacement to unlock its frozen selection.
    public func canChooseInstallation(_ target: WorkflowModelSelectionTarget) -> Bool {
        guard allowsSelection(target),
              let node = graph?.nodes.first(where: { $0.id == target.nodeID }),
              node.recipeInstallation == nil else { return false }
        if target.canChangeModel { return true }
        guard !isRunning, let route = DeclaredModel.route(target.operationID),
              route.kind == target.kind, route.identity == target.previousIdentity else { return false }
        return WorkflowModelRoutes.permitsSelection(
            operationID: target.operationID, modelID: target.previousIdentity)
    }

    public func allowsSelection(_ target: WorkflowModelSelectionTarget) -> Bool {
        isCurrent(target) && !(target.canFollowDefault && isRunning && editingOriginalID == target.scope?.rootID)
    }
    /// The inspector action means the exact choice that was shown, even when a
    /// new installation or preference arrives without changing the graph.
    public func validateAutomaticModel(_ displayed: WorkflowModelResolution,
                                       for target: WorkflowModelSelectionTarget) throws -> String {
        guard isCurrent(target), target.previousIdentity.isEmpty, displayed.isAutomatic,
              let identity = displayed.identity, let node = graph?.nodes.first(where: { $0.id == target.nodeID }),
              modelSelection(for: node) == displayed else {
            throw DIssue(code: "workflow.controller.modelTargetChanged")
        }
        try target.validateSelection(identity)
        return identity
    }

    public func bindModel(_ identity: String, to target: WorkflowModelSelectionTarget) {
        guard isCurrent(target) else { reportIssue(.init("目标节点已改变，模型未绑定到其他节点。", code: "workflow.controller.modelTargetChanged")); return }
        guard allowsSelection(target) else {
            reportIssue(.init("A fixed model node cannot change model identity.", code: "workflow.model.fixedIdentity"))
            return
        }
        do { try target.validateSelection(identity) }
        catch { reportIssue(error as? DIssue ?? .init(error.localizedDescription, code: "workflow.node.prepare.identityMismatch")); return }
        guard identity != target.previousIdentity else { return }
        edit { graph in
            guard let i = graph.nodes.firstIndex(where: { $0.id == target.nodeID }) else { return }
            graph.nodes[i].recipeInstallation = nil
            graph.nodes[i].parameters["modelID"] = .text(identity)
            graph.nodes[i].selectedFromDefault = true
        }
    }

    public func setParameter(nodeID: UUID, key: String, value: WorkflowScalar) {
        if key == "modelID" {
            guard let target = modelSelectionTarget(nodeID: nodeID), let identity = value.string else { return }
            bindModel(identity, to: target)
            return
        }
        edit { g in
            guard let i = g.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            g.nodes[i].parameters[key] = value
        }
    }
    public func followDefault(_ target: WorkflowModelSelectionTarget) {
        guard allowsSelection(target), target.canFollowDefault else { return }
        edit { graph in
            guard let i = graph.nodes.firstIndex(where: { $0.id == target.nodeID }) else { return }
            graph.nodes[i].recipeInstallation = nil
            graph.nodes[i].parameters["modelID"] = .text("")
            graph.nodes[i].selectedFromDefault = nil
        }
    }
    public func setDataConfiguration(nodeID: UUID, value: WorkflowDataConfiguration?) {
        edit { graph in
            guard let index = graph.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            try value?.schema?.validateDefinition(); try value?.value?.validate()
            graph.nodes[index].dataConfiguration = value
        }
    }
    public func connect(source: UUID, sourcePort: String, target: UUID, targetPort: String) {
        edit { $0.connections.append(.init(sourceNode: source, sourcePort: sourcePort, targetNode: target, targetPort: targetPort)) }
    }
    /// One guarded edit so changing the type and attaching the wire share undo,
    /// graph validation, and the running-graph copy boundary.
    public func acceptContainerConnection(_ edge: WorkflowConnection, kind: WorkflowDataKind) {
        edit { graph in
            guard let index = graph.nodes.firstIndex(where: { $0.id == edge.targetNode }),
                  WorkflowAssetContainer.hasSelectableInput(graph.nodes[index].operationID),
                  graph.nodes[index].parameters["kind"] != .text("auto"), edge.targetPort == "input",
                  !graph.connections.contains(where: { $0.targetNode == edge.targetNode }),
                  let source = graph.nodes.first(where: { $0.id == edge.sourceNode }),
                  kind != .receipt,
                  registry.definition(for: source, tools: tools,
                    inferred: registry.inferredContainerKinds(in: graph, tools: tools))?
                    .outputs.first(where: { $0.id == edge.sourcePort })?.kinds == [kind] else { return }
            graph.nodes[index].parameters["kind"] = .text(kind.rawValue)
            graph.connections.append(edge)
        }
    }

    public func disconnect(_ connectionID: UUID) { edit { $0.connections.removeAll { $0.id == connectionID } } }
    public func undo() { guard canUndo, let value = undoStack.popLast() else { return }; redoStack.append(editSnapshot); applyHistory(value) }
    public func redo() { guard canRedo, let value = redoStack.popLast() else { return }; undoStack.append(editSnapshot); applyHistory(value) }
    public func addCombination(_ choice: WorkflowCombination) {
        guard canEditCanvas, choice.supported(in: registry) else { return }
        do {
            let usable = modelChoices.filter { option in
                guard [.image, .video, .music].contains(option.kind), let operation = WorkflowModelRoutes.operation(for: option),
                      let definition = registry.operation(operation)?.definition else { return false }
                var probe = definition.makeNode()
                probe.parameters["modelID"] = .text(option.id)
                guard let selected = modelSelection(for: probe) else { return false }
                return selected.blocker == nil && selected.installation != nil
            }
            let next = try choice.graph(in: registry, choices: usable, text: creationText)
            undoStack.append(editSnapshot); redoStack = []
            graphs.append(next); selectedGraphID = next.id; selectedNodeID = next.nodes.first?.id
        } catch {
            reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed"))
        }
    }
    public func canAddExample(_ name: String) -> Bool {
        guard canEditCanvas else { return false }
        switch name {
        case "textToImage": return WorkflowModelRoutes.offersOperation("d.image.generate")
        case "image": return WorkflowModelRoutes.offersOperation("d.image.generate") && WorkflowModelRoutes.offersOperation("d.text.rewrite")
        case "container": return WorkflowModelRoutes.offersOperation(WorkflowModelRoutes.qwen35)
        case "file", "template", "containerImages": return true
        default: return WorkflowModelRoutes.offersOperation("d.text.rewrite")
        }
    }
    public func addExample(_ name: String) {
        guard canAddExample(name) else { return }
        let next: WorkflowGraph
        switch name {
        case "textToImage": next = WorkflowExamples.textToImage(text: creationText)
        case "containerImages":
            do { next = try WorkflowExamples.imageContainerReview(text: creationText) } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")); return }
        case "container": next = WorkflowExamples.assetReview(text: creationText); case "image": next = WorkflowExamples.image(text: creationText); case "file": next = WorkflowExamples.file(text: creationText)
        case "template": next = WorkflowExamples.template(text: creationText); default: next = WorkflowExamples.text(text: creationText) }
        undoStack.append(editSnapshot); redoStack = []; graphs.append(next); selectedGraphID = next.id; selectedNodeID = next.nodes.first?.id
    }
    public func canAddLanguageExample(_ choice: WorkflowLanguageExample) -> Bool {
        guard canEditCanvas else { return false }
        switch choice {
        case .images, .multimodal:
            // The image template invokes a required JSON planning tool.
            return WorkflowModelRoutes.offersOperation("d.model.language")
        case .data, .music: return true
        }
    }
    public func addLanguageExample(_ choice: WorkflowLanguageExample) {
        guard canAddLanguageExample(choice) else { return }
        do {
            let bundle = try WorkflowLanguageExamples.make(choice, text: creationText)
            // Every addition is an independent editable copy. Tool identity and
            // digest remain fixed for existing instances; never overwrite them.
            let combined = tools + bundle.tools
            _ = try WorkflowPlanCompiler(registry: registry).compile(bundle.graph, tools: combined)
            undoStack.append(editSnapshot); redoStack = []
            tools = combined; graphs.append(bundle.graph); selectedGraphID = bundle.graph.id
            selectedNodeID = bundle.graph.nodes.first?.id; errorMessage = nil
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func attach(_ reference: WorkflowAssetReference, nodeID: UUID) {
        edit { g in guard let i = g.nodes.firstIndex(where: { $0.id == nodeID }), registry.operation(g.nodes[i].operationID)?.definition.interaction == .assetInput else { throw DIssue(code: "workflow.issue.fileInputNodeRequired") }; g.nodes[i].assetReference = reference }
    }
    public func importFile(_ url: URL, nodeID: UUID, mode: AssetImportMode = .copy) async {
        guard canEditCanvas else { return }
        guard let target = assetBindingTarget(nodeID: nodeID) else { return }
        do {
            let asset = try await services.store.importWorkflowMediaFile(at: url, mode: mode)
            guard canEditCanvas, isCurrent(target) else { throw DIssue(code: "workflow.issue.importTargetChanged") }
            attach(asset.record.reference, nodeID: nodeID)
            guard graph?.nodes.first(where: { $0.id == nodeID })?.assetReference == asset.record.reference else { throw DIssue(code: "workflow.issue.importSavedUnbound") }
            try await persist(); await onChange()
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func publishText(_ text: String, origin: String, target suppliedTarget: WorkflowCanvasInsertionTarget? = nil) async {
        guard let target = suppliedTarget ?? canvasInsertionTarget(), isCurrentTextPublication(target) else {
            reportIssue(.init("目标流程已改变或当前不可编辑，文稿未发布。", code: "workflow.controller.documentTargetChanged")); return
        }
        let execution = activeRunID, original = editingOriginalID
        let copy = target.rootID.flatMap { editingCopies[$0] }
        var published = false
        do {
            try Task.checkCancellation()
            let asset = try await services.store.publishWorkflowAsset(data: Data(text.utf8), mediaType: "text/plain",
                name: creationText("workflow.creation.publishedText", "Published Text"), operationID: "d.text.publish", details: ["origin": origin])
            published = true
            try await afterTextPublication()
            try Task.checkCancellation()
            guard isCurrentTextPublication(target), activeRunID == execution, editingOriginalID == original,
                  target.rootID.flatMap({ editingCopies[$0] }) == copy else {
                throw DIssue(code: "workflow.issue.documentTargetChanged")
            }
            // Preserve the existing first-publication text example. Only an
            // originally empty project may take this path, never a changed selection.
            if target.rootID == nil {
                if canAddExample("text") { addExample("text") } else { addBlankGraph() }
            }
            guard let operation = registry.operation("d.asset.reference") else { throw DIssue(code: "workflow.issue.documentNodeUnavailable") }
            var node = makeNewNode(operation.definition); node.assetReference = asset.record.reference; node.title = creationText("workflow.creation.publishedText", "Published Text")
            edit { g in g.nodes.append(node); g.layout.append(.init(nodeID: node.id, x: 40, y: 360)) }
            guard graph?.nodes.contains(where: { $0.id == node.id }) == true else {
                throw DIssue(code: "workflow.issue.documentNodeNotAdded")
            }
            selectedNodeID = node.id; try await persist()
        } catch {
            errorMessage = published
                ? "文稿素材已保存；流程插入或保存未完成：\(error.localizedDescription)"
                : "文稿未发布：\(error.localizedDescription)"
            errorCode = published ? "workflow.controller.documentPublishedPendingWorkflow" : "workflow.controller.documentNotPublished"
            errorArguments = DIssue.causeArguments(for: error)
        }
        // The asset is independently durable, including when insertion is refused.
        // Closed owners must not be read again merely to refresh presentation.
        if published, !closed, !closing, projectInstanceID == target.instanceID {
            await refreshAvailableAssets(instanceID: target.instanceID)
            if !closed, !closing { await onChange() }
        }
    }

    private func isCurrentTextPublication(_ target: WorkflowCanvasInsertionTarget) -> Bool {
        guard canEditCanvas, projectID == target.projectID, projectInstanceID == target.instanceID else { return false }
        if target.rootID == nil {
            return graphs.isEmpty && target.bodyID == nil && target.path.isEmpty && graphEditToken == target.revision
        }
        // Appending an independent asset does not consume graph configuration.
        // Re-read the current body only after identity matches, preserving edits
        // and layout changes without treating an ancestor layout revision as stale.
        return rootGraph?.id == target.rootID && graph?.id == target.bodyID && bodyPath == target.path &&
            !(isRunning && editingOriginalID == target.rootID && target.rootID.flatMap { editingCopies[$0] }.flatMap { id in graphs.first { $0.id == id } } != nil)
    }

    // One current-scope display cache, owned by this controller. Generations are
    // observed even on warm reads; derived cache writes never publish view changes.
    private(set) var displayGraphGeneration: UInt64 = 0
    private(set) var displayHistoryGeneration: UInt64 = 0
    private(set) var displayToolGeneration: UInt64 = 0
    @ObservationIgnored var displaySnapshot = NodeDisplaySnapshot()
    #if DEBUG
    @ObservationIgnored var displayAnalysisCount = 0
    @ObservationIgnored var displayHistoryCount = 0
    #endif

    /// Check the selected calls and unconditional invocations, without entering
    /// unselected branches or assuming that a map has a nonempty input.
    public func previewIssue(in slice: WorkflowScopeSlice, allowReuse: Bool) async -> DIssue? {
        guard let graph = rootGraph else { return DIssue("No graph", code: "workflow.issue.workflowRequired") }
        let plan: WorkflowPlan
        let defaults = services.capturedModelDefaults()
        do {
            plan = try WorkflowPlanBinding.freeze(slice.plan, defaults: defaults, registry: registry)
        } catch {
            return (error as? DIssue) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed")
        }
        let frozen = services.freezeModels(in: graph, using: defaults)
        var outputs: [UUID: [String: WorkflowValue]] = [:]
        var pending: [(WorkflowPlannedStep, UUID)] = []
        // Only a local, non-public literal is immutable here. An invocation
        // argument or a scoped boundary can replace the displayed default.
        func literal(_ step: WorkflowPlannedStep, in plan: WorkflowPlan) -> WorkflowDatum? {
            guard let input = step.inputs.first(where: { $0.port == "input" }), input.sourcePort == "output",
                  let source = plan.steps.first(where: { $0.id == input.sourceNode }),
                  case .call = source.kind, source.node.operationID == "d.value.input",
                  source.node.parameters["publicName"]?.string?.isEmpty != false,
                  let value = source.node.dataConfiguration?.value, (try? value.validate()) != nil else { return nil }
            return value
        }
        func collect(_ step: WorkflowPlannedStep, in plan: WorkflowPlan, owner: UUID) {
            pending.append((step, owner))
            let required: WorkflowPlan
            switch step.kind {
            case .invoke(_, let body): required = body
            case .map(let body, false):
                guard case .list(_, let items)? = literal(step, in: plan),
                      (1...4096).contains(items.count) else { return }
                required = body
            case .branch(let predicate, let yes, let no):
                guard let value = literal(step, in: plan), let choice = try? predicate.matches(value) else { return }
                required = choice ? yes : no
            default: return
            }
            for inner in required.steps { collect(inner, in: required, owner: owner) }
        }
        // The compiler supplies dependency order. Reuse is safe to predict only
        // if all upstream versions are already known, including a shared diamond.
        for step in plan.steps {
            if allowReuse, !runs.isEmpty, case .call = step.kind {
                var inputs: [String: WorkflowValue] = [:]
                for edge in step.inputs { inputs[edge.port] = outputs[edge.sourceNode]?[edge.sourcePort] }
                if inputs.count == step.inputs.count,
                   let cached = await reusableResult(node: step.node, graph: frozen, inputs: inputs) {
                    outputs[step.id] = cached.outputs
                    continue
                }
            }
            collect(step, in: plan, owner: step.id)
        }
        for (step, owner) in pending {
            let node = step.node
            let ports = Set(step.inputs.map(\.port))
            if let issue = registry.connectionIssue(for: node, present: ports, owner: owner, tools: tools) { return issue }
            switch node.operationID {
            case "d.asset.reference" where node.assetReference == nil:
                return DIssue("Missing asset", nodeID: owner, code: "workflow.validation.projectAssetNotSelected")
            case "d.text.rewrite" where !ports.contains("input") && node.parameters["fallbackText"]?.string?.isEmpty != false:
                return DIssue("Missing rewrite input", nodeID: owner, code: "workflow.validation.rewriteTextEmpty")
            case WorkflowModelRoutes.ace where !ports.contains("source") && ["cover", "repaint"].contains(node.parameters["mode"]?.string ?? ""):
                return DIssue("Missing source audio", nodeID: owner, code: "workflow.input.aceSourceRequired")
            default: break
            }
            if step.effect == .externalExport, services.destination == nil {
                return DIssue("Missing export destination", nodeID: owner, code: "workflow.issue.exportGrantRequired")
            }
            if let definition = registry.definition(for: node),
               var issue = WorkflowPromptCheck.issue(for: node, definition: definition, connected: Set(ports)) {
                issue.nodeID = owner
                return issue
            }
        }
        for (step, owner) in pending {
            guard case .call = step.kind, let kind = registry.operation(step.node.operationID)?.definition.modelKind else { continue }
            if let issue = frozenModelIssue(step.node, owner: owner) { return issue }
            do {
                try Task.checkCancellation()
                try await services.checkPlannedModel(step.node, kind: kind, hasReference: step.inputs.contains { $0.port == "ref" })
            } catch {
                var issue = (error as? DIssue) ?? DIssue.presentation(for: error)
                    ?? DIssue(error.localizedDescription, code: "state.model.installationUnavailable")
                issue.nodeID = owner
                return issue
            }
        }
        return nil
    }

    func persistNewRun(_ run: WorkflowRun) async throws {
        try await admitRuns(runs + [run])
        runs.append(run); activeRunID = run.id
        do { try await persist() }
        catch {
            // The first checkpoint did not return success. No call was
            // dispatched. Keep IDs, seed, pins and explicit retry intent.
            if let i = runs.firstIndex(where: { $0.id == run.id }), var cp = runs[i].planCheckpoint {
                cp.state = cancelled ? .cancelled : .interrupted
                for j in cp.records.indices where [.queued, .running, .cancelling].contains(cp.records[j].step.status) {
                    cp.records[j].step.status = cancelled ? .cancelled : .interrupted
                }
                capture(cp, runIndex: i)
            }
            throw error
        }
    }

    func persist() async throws {
        guard !closed, !toolPublicationBusy, readOnlyReason == nil else { throw DIssue(readOnlyReason ?? "项目已关闭或节点正在保存。", code: readOnlyCode ?? "workflow.readOnly.closedOrSaving", arguments: readOnlyArguments ?? [:]) }
        // Chain the complete transaction, including its read, so actor reentrancy cannot lose another save.
        let generation = contentGeneration, token = UUID()
        savingToken = token
        let preceding = writeTail, store = services.store, capturedGraphs = graphs, capturedRuns = runs, capturedTools = tools, capturedBatches = batchStages, capturedSubmissions = containerSubmissions, capturedCollection = collectionRequests
        let task = Task { @MainActor in
            if let preceding { _ = try? await preceding.value }
            let state = try await store.workflowState()
            guard let archive = state.archive else { throw DIssue(state.readOnlyReason ?? "流程只读。", code: state.readOnlyCode ?? "workflow.readOnly.workflow", arguments: state.readOnlyArguments ?? [:]) }
            try self.beforeHistorySave()
            _ = try await store.saveWorkflow(graphs: capturedGraphs, runs: capturedRuns, expectedRevision: archive.revision, tools: capturedTools, batchStages: capturedBatches.isEmpty ? nil : capturedBatches, containerSubmissions: capturedSubmissions.isEmpty ? nil : capturedSubmissions, collectionRequests: capturedCollection.isEmpty ? nil : capturedCollection)
        }
        writeTail = task; isSaving = true
        do {
            try await task.value
            savedContentGeneration = max(savedContentGeneration, generation)
            if savingToken == token { persistenceFailed = false; isSaving = false }
            await refreshAssets()
        } catch {
            if savingToken == token { persistenceFailed = true; isSaving = false }
            throw error
        }
    }
    public func save() async {
        let pendingStop = pendingPausedStopRunID
        do { try await persist(); if pendingPausedStopRunID == pendingStop { pendingPausedStopRunID = nil }; setProgress(.init("workflowSaved")); await onChange() }
        catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func saveExplicitEdits() async throws { try await persist(); await onChange() }


}
