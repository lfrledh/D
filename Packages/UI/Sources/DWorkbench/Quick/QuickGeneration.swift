import Foundation
import DInference
import Observation

/// Only explicit full-result operations create a record. A historical copy marker,
/// library membership or a body-only transfer is never evidence of an operation.
struct QuickCollectionRecord: Codable, Equatable, Sendable {
    let target: WorkflowController.CollectionTarget
    let destination: WorkflowAssetReference
    var saved: Bool

    func matches(_ record: WorkflowAssetRecord) -> Bool {
        let source = target.source
        guard record.reference == destination, source.assetID == destination.assetID,
              source.kind == destination.kind, PitchSourceIdentity.isDigest(source.sha256) else { return false }
        if target.sourceInstanceID == target.instanceID { return source == destination }
        if source == destination { return true } // independently restored exact version
        return record.operationID == "d.asset.explicit-copy" &&
            record.metadata["copiedFromProject"] == source.projectID.uuidString &&
            record.metadata["copiedFromVersion"] == source.version.uuidString &&
            record.metadata["copiedFromSHA256"] == source.sha256 &&
            (source.kind == .notes || source.kind == .chords || source.sha256 == destination.sha256)
    }

    func receipt(in manifest: ProjectManifest, collection: WorkflowAssetCollection) -> WorkflowController.CollectionReceipt? {
        guard target.instanceID == manifest.effectiveInstanceID, destination.projectID == manifest.id,
              target.name == manifest.name else { return nil }
        if collection.contains(.asset(destination)) {
            return .saved(target, destination: destination, reused: true)
        }
        // A removed or undone saved item must never reappear as a retry.
        guard !saved else { return nil }
        return .failed(target, .init("Retained copy", code: "workflow.issue.collectionCopyRetained"), copyRetained: true)
    }
}

public extension WorkflowController.CollectionReceipt {
    var target: WorkflowController.CollectionTarget {
        switch self {
        case .saved(let target, _, _), .failed(let target, _, _), .cancelled(let target): return target
        }
    }

    /// A retry continues the selected operation. Choosing another project is a new action.
    func retryTarget(source: ProjectManifest, reference: WorkflowAssetReference,
                     destination: ProjectManifest) -> WorkflowController.CollectionTarget? {
        guard case .failed(let target, _, _) = self,
              target.source == reference, source.id == reference.projectID,
              source.effectiveInstanceID == target.sourceInstanceID,
              destination.effectiveInstanceID == target.instanceID, destination.name == target.name else { return nil }
        return target
    }

    @MainActor func retryCollection(in controller: WorkflowController, from source: ProjectStore,
                                    isCurrent: () -> Bool) async -> Self {
        guard case .failed(let request, let issue, let retained) = self, !Task.isCancelled, isCurrent(),
              controller.assetLibraryOwner?.instanceID == request.instanceID else { return .cancelled(target) }
        if issue.code == "project.failure.assetLibraryChangedBeforeSave" {
            // Refresh a stale baseline only when Undo/Redo cannot replay older library state.
            guard controller.canEditLibraryMetadata, !controller.canUndoCollection, !controller.canRedoCollection else {
                return .failed(request, WorkflowIssue(issue.reason, code: "quick.collect.reopen"), copyRetained: retained)
            }
            await controller.initializeAssetCollection()
        }
        if retained {
            return await controller.retryRetainedCollection(request, isCurrent: isCurrent)
        }
        return await controller.collectResult(request, from: source, isCurrent: isCurrent)
    }

    /// The viewer reads and verifies this exact version from the destination store.
    /// Neither the source project nor the current library filter participates in lookup.
    func viewDestination(in manifest: ProjectManifest) -> WorkflowAssetReference? {
        guard case .saved(let target, let destination, _) = self,
              manifest.effectiveInstanceID == target.instanceID, manifest.id == destination.projectID,
              target.name == manifest.name, target.source.assetID == destination.assetID,
              target.source.kind == destination.kind,
              manifest.assets.contains(where: { $0.id == destination.assetID }) else { return nil }
        return destination
    }
}

/// One prompt stem for presentation names and Quick export suggestions.
public enum GeneratedAssetName {
    public static func stem(_ prompt: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/:"))
        let clean = prompt.components(separatedBy: forbidden).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = String(clean.prefix(24).prefix { !"，。,.；;".contains($0) }).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return stem
    }

    static func title(prompt: String, project: String, existing: [ProjectAsset]) -> String {
        // Respect the tightest media name limit without splitting graphemes.
        func prefix(_ text: String, bytes: Int) -> String {
            var result = ""
            for ch in text {
                guard result.utf8.count + ch.utf8.count <= bytes else { break }
                result.append(ch)
            }
            return result
        }
        let name = prefix(stem(prompt), bytes: 256)
        if !name.isEmpty { return name }
        let taken = Set(existing.map(\.name))
        var ordinal = 1
        while true {
            let suffix = " " + String(ordinal)
            let candidate = prefix(project, bytes: 256 - suffix.utf8.count) + suffix
            if !taken.contains(candidate) { return candidate }
            ordinal += 1
        }
    }
}

/// Quick creation is a single existing operation, not a hidden workflow graph.
public struct QuickDraft: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var node: WorkflowNode
    public var inputs: [String: WorkflowValue]
    public var fieldText: [String: String] = [:]
    public var attempts = 1
    public init(id: String, node: WorkflowNode, inputs: [String: WorkflowValue] = [:]) {
        self.id = id; self.node = node; self.inputs = inputs
    }
}
public struct QuickRunRecord: Codable, Sendable, Equatable, Identifiable {
    public var languageEnd: WorkflowLanguageEnd? = nil
    public var executionRecords: [InferenceExecutionRecord]? = nil
    public enum Status: String, Codable, Sendable { case running, completed, partial, cancelled, failed, interrupted }
    public let id: UUID
    public let draft: QuickDraft
    public let createdAt: Date
    public var batchID: UUID? = nil
    public var attemptIndex: Int? = nil
    public var retryOf: UUID? = nil
    public var installationID: UUID? = nil
    public var status: Status
    public var outputs: [String: WorkflowValue]
    public var candidates: [WorkflowCandidate]
    public var issue: String? { didSet { issueCode = nil; issueArguments = nil } }
    public var issueCode: String? = nil
    public var issueArguments: [String: String]? = nil
    mutating func retainFailure(_ error: any Error) {
        issue = error.localizedDescription
        let presentation = WorkflowIssue.presentation(for: error)
        issueCode = presentation?.code; issueArguments = presentation?.arguments
    }
}
/// Output-family navigation does not restrict the selected model's input ports.
public enum QuickCategory: String, Codable, Sendable, CaseIterable {
    case text, image, video, audio
    public static func category(for operationID: String) -> QuickCategory? {
        WorkflowRegistry.standard.operation(operationID)?.definition.quickCategory
    }
}
public enum QuickTextPresentation: String, Codable, Sendable { case chat, single }
public struct QuickNavigationState: Codable, Sendable, Equatable {
    public var selected: QuickCategory
    public var lastDrafts: [String: String]
    public init(selected: QuickCategory, lastDrafts: [String: String] = [:]) {
        self.selected = selected; self.lastDrafts = lastDrafts
    }
}
public struct QuickCreationState: Codable, Sendable, Equatable {
    public var version = 1
    public var revision: UInt64 = 0
    public var selectedDraftID: String?
    public var navigation: QuickNavigationState?
    public var textPresentation: QuickTextPresentation?
    public var drafts: [QuickDraft] = []
    public var runs: [QuickRunRecord] = []
    public init() {}
    func checkedPublication() throws -> Data {
        guard drafts.count <= 512, runs.count <= ProjectStorageBudget.quickRuns else {
            throw WorkflowIssue("快速记录超过安全上限；原记录未被替换。", code: "project.failure.quickRecordSizeLimit")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= ProjectStorageBudget.quickLimit(runs: runs.count),
              ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalQuickBytes) else {
            throw WorkflowIssue("快速记录超过安全上限；原记录未被替换。", code: "project.failure.quickRecordSizeLimit")
        }
        return data
    }

    public func validate() throws {
        guard version == 1, drafts.count <= 512, runs.count <= ProjectStorageBudget.quickRuns,
              Set(drafts.map(\.id)).count == drafts.count, Set(runs.map(\.id)).count == runs.count,
              selectedDraftID == nil || drafts.contains(where: { $0.id == selectedDraftID }) else {
            throw WorkflowIssue("快速记录的版本或内容无效，已保留原件。", code: "quick.failure.recordVersionOrContentInvalid")
        }
        if let navigation {
            for (category, draftID) in navigation.lastDrafts {
                guard let family = QuickCategory(rawValue: category),
                      let draft = drafts.first(where: { $0.id == draftID }),
                      QuickCategory.category(for: draft.node.operationID) == family else {
                    throw WorkflowIssue("快速分类记录无效，原件未改。", code: "quick.failure.categoryRecordInvalid")
                }
            }
            guard selectedDraftID == navigation.lastDrafts[navigation.selected.rawValue] else {
                throw WorkflowIssue("快速分类与所选草稿不一致，原件未改。", code: "quick.failure.categoryDraftMismatch")
            }
        }
        func validateDraft(_ draft: QuickDraft) throws {
            guard !draft.id.isEmpty, draft.id.utf8.count <= 2048,
                  (1...8).contains(draft.attempts),
                  WorkflowRegistry.standard.operation(draft.node.operationID)?.definition.modelKind != nil else {
                throw WorkflowIssue("快速记录包含未知模型操作，不能覆盖。", code: "quick.failure.recordUnknownModelOperation")
            }
        }
        for draft in drafts { try validateDraft(draft) }
        for run in runs { try validateDraft(run.draft) }
    }
}

@MainActor @Observable public final class QuickGenerationController {
    @ObservationIgnored public var creationText: @MainActor (String, String) -> String = { _, fallback in fallback }
    public private(set) var state = QuickCreationState()
    public private(set) var error: String? { didSet { errorCode = nil; errorArguments = [:] } }
    public private(set) var errorCode: String?
    public private(set) var errorArguments: [String: String] = [:]
    public private(set) var isLoaded = false
    public private(set) var isRunning = false
    public var isImporting: Bool { !inputActivities.isEmpty }
    private var isArchivingDraft = false
    private var inputActivities = Set<UUID>()
    @ObservationIgnored private var cancelledInputActivities = Set<UUID>()
    @ObservationIgnored private var inputDrainWaiters: [CheckedContinuation<Void, Never>] = []
    /// File preparation joins the same owner/close boundary as generation.
    public func beginInputActivity() throws -> UUID {
        try Task.checkCancellation()
        guard !isArchivingDraft else {
            throw WorkflowIssue("Quick Generation is busy.", code: "quick.failure.importRunOrSavePending")
        }
        guard isLoaded, allowsSubmission() else { throw WorkflowIssue("快速工作区已关闭或正在切换。", code: "quick.failure.workspaceClosedOrSwitching") }
        let id = UUID(); inputActivities.insert(id); return id
    }
    public func checkInputActivity(_ id: UUID) throws {
        try Task.checkCancellation()
        guard inputActivities.contains(id), !cancelledInputActivities.contains(id) else {
            throw CancellationError()
        }
    }
    public func endInputActivity(_ id: UUID) {
        inputActivities.remove(id); cancelledInputActivities.remove(id)
        if inputActivities.isEmpty {
            let waiters = inputDrainWaiters; inputDrainWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }
    public private(set) var phase = ""
    public private(set) var progressPresentation: WorkflowProgressMessage?
    public var executionPhase: String? {
        guard let current = executionActivity?.current, current.stepID == activeRunID else { return nil }
        return current.phase
    }
    public private(set) var streamingText = ""
    public private(set) var presentedLanguageResult: WorkflowLanguageContent?
    public private(set) var presentedLanguageRunID: UUID?

    public private(set) var saveIssue: String? { didSet { saveIssueCode = nil; saveIssueArguments = [:] } }
    public private(set) var saveIssueCode: String?
    public private(set) var saveIssueArguments: [String: String] = [:]
    private func report(_ failure: any Error) {
        error = failure.localizedDescription
        let presentation = WorkflowIssue.presentation(for: failure)
        errorCode = presentation?.code; errorArguments = presentation?.arguments ?? [:]
    }
    private func reportSave(_ failure: any Error) {
        saveIssue = failure.localizedDescription
        let presentation = WorkflowIssue.presentation(for: failure)
        saveIssueCode = presentation?.code; saveIssueArguments = presentation?.arguments ?? [:]
    }

    public private(set) var pendingSaveRunID: UUID?
    public private(set) var isCancelling = false
    @ObservationIgnored private var stopSignal: Task<Void, Never>?
    @ObservationIgnored private var executingRunID: UUID?
    public private(set) var activeRunID: UUID?
    /// Navigation and the submitted draft can change independently.
    public var activeCategory: QuickCategory? {
        guard let activeRunID, let run = state.runs.last(where: { $0.id == activeRunID }) else { return nil }
        return QuickCategory.category(for: run.draft.node.operationID)
    }
    public let store: ProjectStore
    @ObservationIgnored private let ownsAdmittedBatch: @MainActor () -> Bool
    @ObservationIgnored private let allowsSubmission: @MainActor () -> Bool
    @ObservationIgnored private let makeServices: @MainActor () throws -> WorkflowServices
    // Observe the separately owned activity leaf even while services are detached for saving.
    private var executionActivity: WorkflowCallActivityState?
    public var executionSnapshot: WorkflowCallActivity? {
        guard let value = executionActivity?.current,
              activeRunID == value.stepID || (activeRunID == nil && value.finished),
              let run = state.runs.last(where: { $0.id == value.stepID }) else { return nil }
        return value.quickSnapshot(run)
    }
    @ObservationIgnored private var services: WorkflowServices?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var writeTail: Task<Void, Error>?
    @ObservationIgnored private var diskRevision: UInt64 = 0
    @ObservationIgnored private var writeToken: QuickCreationWriteToken?
    @ObservationIgnored private var checkDraftPublication = false
    @ObservationIgnored private var archivePublication: Task<Void, Error>?
    @ObservationIgnored private var isLoading = false

    public init(store: ProjectStore, ownsAdmittedBatch: (@MainActor () -> Bool)? = nil, allowsSubmission: @escaping @MainActor () -> Bool = { true }, makeServices: @escaping @MainActor () throws -> WorkflowServices) {
        self.ownsAdmittedBatch = ownsAdmittedBatch ?? allowsSubmission
        self.store = store; self.allowsSubmission = allowsSubmission; self.makeServices = makeServices
    }
    public var category: QuickCategory {
        state.navigation?.selected ?? draft.flatMap { QuickCategory.category(for: $0.node.operationID) } ?? .text
    }
    public var textPresentation: QuickTextPresentation { state.textPresentation ?? .chat }
    public func selectTextPresentation(_ value: QuickTextPresentation) {
        guard isLoaded else { return }
        state.textPresentation = value; scheduleSave()
    }
    public func selectCategory(_ value: QuickCategory) {
        guard isLoaded else { return }
        var navigation = state.navigation ?? navigationFromExistingDrafts()
        navigation.selected = value
        state.selectedDraftID = navigation.lastDrafts[value.rawValue]
        state.navigation = navigation; scheduleSave()
    }
    private func navigationFromExistingDrafts() -> QuickNavigationState {
        var navigation = QuickNavigationState(selected: category)
        for draft in state.drafts {
            if let family = QuickCategory.category(for: draft.node.operationID) {
                navigation.lastDrafts[family.rawValue] = draft.id
            }
        }
        if let draft, let family = QuickCategory.category(for: draft.node.operationID) {
            navigation.lastDrafts[family.rawValue] = draft.id
        }
        return navigation
    }
    public var draft: QuickDraft? { state.drafts.first { $0.id == state.selectedDraftID } }
    public var definition: WorkflowOperationDefinition? {
        draft.flatMap { WorkflowRegistry.standard.definition(for: $0.node) }
    }
    public var visibleRuns: [QuickRunRecord] {
        state.runs.filter { $0.draft.id == state.selectedDraftID }.reversed()
    }
    /// History only. The frozen inputs are not editable drafts or current results.
    public var removedDraftRuns: [QuickRunRecord] {
        let live = Set(state.drafts.map(\.id))
        let family = category
        return state.runs.filter {
            !live.contains($0.draft.id) && QuickCategory.category(for: $0.draft.node.operationID) == family
        }.reversed()
    }
    public var visibleStreamingText: String {
        guard let id = activeRunID, state.runs.first(where: { $0.id == id })?.draft.id == state.selectedDraftID else { return "" }
        return streamingText
    }
    public var inputIssue: String? { inputValidationIssue?.localizedDescription }
    public var inputIssueCode: String? { inputValidationIssue?.code }
    public var inputIssueArguments: [String: String] { inputValidationIssue?.arguments ?? [:] }
    public var audioRequiresWorkflow: Bool { draft.map(QuickAudioPresentation.requiresWorkflow) ?? false }
    private var inputValidationIssue: WorkflowIssue? { draft.flatMap { Self.validationIssue($0) ?? QuickAudioPresentation.batchIssue($0) } }
    public static func validationIssue(_ draft: QuickDraft, forCanvas: Bool = false) -> WorkflowIssue? {
        guard let definition = WorkflowRegistry.standard.definition(for: draft.node) else { return WorkflowIssue("Unknown operation", code: "quick.failure.unknownOperation") }
        if let model = draft.node.parameters["modelID"]?.string,
           !WorkflowModelRoutes.permitsSelection(operationID: draft.node.operationID, modelID: model) {
            return WorkflowIssue("This model is unavailable.", code: "model.availability.notInThisVersion")
        }
        if !forCanvas, let issue = QuickAudioPresentation.validationIssue(draft) { return issue }
        guard (1...8).contains(draft.attempts) else { return WorkflowIssue("快速生成一次支持 1–8 次独立尝试。", code: "quick.failure.independentAttemptCountLimit") }
        for field in definition.fields {
            guard let raw = draft.fieldText[field.id] else { continue }
            switch field.kind {
            case .integer: if Int(raw) == nil { return WorkflowIssue(field.title + "需要整数", code: "quick.failure.fieldNeedsInteger", arguments: ["field": field.id]) }
            case .decimal: if Double(raw)?.isFinite != true { return WorkflowIssue(field.title + "需要有效数值", code: "quick.failure.fieldNeedsNumber", arguments: ["field": field.id]) }
            default: break
            }
        }
        for port in definition.inputs where port.assetListKind != nil {
            guard let value = draft.inputs[port.id] else { continue }
            do { _ = try Self.assetItems(from: value, port: port) }
            catch { return WorkflowIssue(port.title + "：" + error.localizedDescription, code: "quick.failure.portInput", arguments: WorkflowIssue.causeArguments(for: error).merging(["port": port.id]) { _, value in value }) }
        }
        do { try WorkflowRegistry.standard.validateInputs(draft.inputs, node: draft.node, connectedPorts: []) }
        catch { return WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "workflow.stepStatus.failed") }
        return nil
    }
    public var canStart: Bool {
        allowsSubmission() && isLoaded && !isRunning && !isArchivingDraft && pendingSaveRunID == nil && saveIssue == nil && inputIssue == nil &&
        draft?.node.parameters["modelID"]?.string?.isEmpty == false
    }
    public func setFieldText(_ key: String, text: String, draftID: String) {
        guard let index = state.drafts.firstIndex(where: { $0.id == draftID }),
              let field = WorkflowRegistry.standard.definition(for: state.drafts[index].node)?.fields.first(where: { $0.id == key }) else { return }
        state.drafts[index].fieldText[key] = text
        switch field.kind {
        case .integer: if let value = Int(text) { state.drafts[index].node.parameters[key] = .integer(value) }
        case .decimal: if let value = Double(text), value.isFinite { state.drafts[index].node.parameters[key] = .decimal(value) }
        default: return
        }
        scheduleSave(edited: draftID)
    }
    public func load() async {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let loaded = try await store.loadQuickCreationStateForWriting()
            state = loaded.state; writeToken = loaded.token; diskRevision = state.revision
            let original = state
            let recovery = original.runs.indices.compactMap { index -> (index: Int, ids: [UUID])? in
                let run = original.runs[index]
                guard [.running, .failed, .cancelled, .interrupted].contains(run.status) else { return nil }
                return (index, [run.id] + run.candidates.map(\.attemptID))
            }
            // Deduplicate the lookup only. Replay runs and attempts in their original order.
            let stepIDs = Set(recovery.lazy.flatMap { $0.ids })
            let assets = stepIDs.isEmpty ? [:] : (try await store.workflowAssets(forStepIDs: stepIDs))
            for (index, ids) in recovery {
                for stepID in ids {
                    for ref in assets[stepID] ?? [] {
                        state.runs[index].outputs["preserved-" + ref.assetID.uuidString] = .asset(ref)
                    }
                }
                if state.runs[index].status == .running {
                    state.runs[index].status = .interrupted
                    state.runs[index].issue = "上次运行中断；已保存的结果仍保留，不会自动重跑。"
                    state.runs[index].issueCode = "quick.failure.interrupted"
                }
            }
            isLoaded = true
            if state != original { try await flush() }
        } catch { self.report(error) }
    }
    @discardableResult public func select(operationID: String, modelID: String) -> Bool {
        guard WorkflowModelRoutes.permitsSelection(operationID: operationID, modelID: modelID),
              let next = selecting(operationID: operationID, modelID: modelID, preserveHistorical: false) else { return false }
        do { try acceptSelection(next); return true }
        catch { report(error); return false }
    }
    /// Run inside selectWorkflowInstallation's synchronous validateTarget, before
    /// it remembers the installation. Commit exactly the state checked here.
    public func prepareModelSelection(operationID: String, modelID: String) throws -> @MainActor () -> Bool {
        guard acceptsSettings, WorkflowModelRoutes.permitsSelection(operationID: operationID, modelID: modelID),
              let next = selecting(operationID: operationID, modelID: modelID, preserveHistorical: false) else {
            throw WorkflowIssue("Destination changed", code: "refinement.shell.targetChanged")
        }
        return try preparedSelection(next)
    }

    private func preparedSelection(_ next: QuickCreationState) throws -> @MainActor () -> Bool {
        try validateSelection(next)
        try Task.checkCancellation()
        let generation = editGeneration, revision = diskRevision
        return { [weak self] in
            guard let self, self.acceptsSettings, self.editGeneration == generation,
                  self.diskRevision == revision else { return false }
            self.state = next
            self.scheduleSave()
            return true
        }
    }
    private func validateSelection(_ next: QuickCreationState) throws {
        guard diskRevision < UInt64.max else { throw WorkflowIssue("Revision limit.", code: "quick.failure.recordRevisionLimit") }
        var proposed = next
        proposed.revision = diskRevision + 1
        _ = try proposed.checkedPublication()
        try proposed.validate()
    }
    private func acceptSelection(_ next: QuickCreationState) throws {
        try validateSelection(next)
        state = next
        scheduleSave()
    }
    /// Restore an existing exact draft; never recreate simplified defaults or execute it.
    public func resumeAudioDraft(_ captured: QuickDraft) throws {
        guard QuickCategory.category(for: captured.node.operationID) == .audio else {
            throw WorkflowIssue("This creation has changed.", code: "quick.audio.draftChanged")
        }
        try resumeMediaDraft(captured)
    }
    public func resumeMediaDraft(_ captured: QuickDraft) throws {
        guard isLoaded, allowsSubmission(), !isRunning, !isImporting, saveIssue == nil, pendingSaveRunID == nil,
              let category = QuickCategory.category(for: captured.node.operationID), !switchPausesAutosave,
              state.drafts.first(where: { $0.id == captured.id }) == captured else {
            throw WorkflowIssue("This creation has changed. Select it again.", code: "quick.audio.draftChanged")
        }
        var navigation = state.navigation ?? navigationFromExistingDrafts()
        navigation.selected = category; navigation.lastDrafts[category.rawValue] = captured.id
        var next = state
        next.navigation = navigation; next.selectedDraftID = captured.id
        try acceptSelection(next)
    }
    private func blankDraft(_ definition: WorkflowOperationDefinition, modelID: String, id: String) -> QuickDraft {
        var node = definition.makeNode { key, fallback in creationText(key, fallback) }
        node.title = creationText("workflow.operation." + definition.id + ".title", definition.title)
        WorkflowRegistry.standard.setInitialModel(modelID, on: &node)
        if definition.quickAudio != nil { node.parameters["promptText"] = .text("") }
        // The text field remains editable; no output from a previous model is reused.
        if WorkflowModelRoutes.isLanguage(definition.id) { node.parameters["outputMode"] = .text("text") }
        if WorkflowModelRoutes.isImage(definition.id) { node.parameters["count"] = .integer(1) }
        return QuickDraft(id: id, node: node)
    }

    private func canFill(_ draft: QuickDraft, blank: QuickDraft) -> Bool {
        draft == blank && (editedDrafts[draft.id] ?? 0) <= persistedEditGeneration &&
            !state.runs.contains { $0.draft.id == draft.id }
    }
    // A transferred draft has an independent ID, unlike the initial empty
    // operation| placeholder. This distinction survives a save and reopen.
    public var pendingSettingsOperation: String? {
        guard let draft, draft.node.parameters["modelID"] == .text(""),
              draft.id != draft.node.operationID + "|" else { return nil }
        return draft.node.operationID
    }
    public var modelSelectionGeneration: UInt64 { editGeneration }
    private var acceptsSettings: Bool {
        !Task.isCancelled && isLoaded && allowsSubmission() && !switchPausesAutosave &&
            !isRunning && !isImporting && saveIssue == nil && pendingSaveRunID == nil
    }

    private func modelDraftID(operationID: String, modelID: String) -> String {
        let original = operationID + "|" + modelID
        // Keep the replacement addressable even if the original run is later
        // removed. Project copies use plain UUIDs and must never be selected here.
        let prefix = "quick-model:"
        if let replacement = state.drafts.first(where: {
            $0.id.hasPrefix(prefix) && $0.node.operationID == operationID &&
                $0.node.parameters["modelID"]?.string == modelID
        }) { return replacement.id }
        if state.drafts.contains(where: { $0.id == original }) ||
            !state.runs.contains(where: { $0.draft.id == original }) { return original }
        return prefix + UUID().uuidString
    }
    private func selecting(operationID: String, modelID: String, preserveHistorical: Bool) -> QuickCreationState? {
        var state = self.state
        guard isLoaded, let operation = WorkflowRegistry.standard.operation(operationID),
              operation.definition.modelKind != nil else { return nil }
        if !preserveHistorical, let pending = pendingSettingsOperation,
           category != .text || textPresentation == .single {
            guard acceptsSettings, operationID == pending,
                  WorkflowModelRoutes.draftChoice(operationID: pending, modelID: modelID) != nil,
                  let index = state.drafts.firstIndex(where: { $0.id == state.selectedDraftID }) else { return nil }
            state.drafts[index].node.parameters["modelID"] = .text(modelID)
            return state
        }
        let key = modelDraftID(operationID: operationID, modelID: modelID)
        if !state.drafts.contains(where: { $0.id == key }) {
            guard preserveHistorical || operation.definition.quickCategory != .audio || operation.definition.quickAudio != nil else { return nil }
            state.drafts.append(blankDraft(operation.definition, modelID: modelID, id: key))
        }
        var navigation = state.navigation ?? navigationFromExistingDrafts()
        if let family = QuickCategory.category(for: operationID) {
            navigation.selected = family; navigation.lastDrafts[family.rawValue] = key
        }
        state.navigation = navigation
        state.selectedDraftID = key
        return state
    }
    public func setParameter(_ key: String, value: WorkflowScalar, draftID: String) {
        guard isLoaded, let index = state.drafts.firstIndex(where: { $0.id == draftID }), key != "modelID" else { return }
        state.drafts[index].node.parameters[key] = value; scheduleSave(edited: draftID)
    }
    /// Replace only this captured draft's six sampler fields and their numeric editor text.
    /// Missing values stay absent on undo of a legacy draft.
    @discardableResult public func replaceSampling(_ values: [String: WorkflowScalar], fieldText: [String: String],
                                                  draftID: String, nodeID: UUID) -> Bool {
        let keys = WorkflowQwenSampling.keys
        guard isLoaded, state.selectedDraftID == draftID,
              let index = state.drafts.firstIndex(where: { $0.id == draftID && $0.node.id == nodeID }),
              WorkflowQwenSampling.recommended(operationID: state.drafts[index].node.operationID, thinking: true) != nil,
              values.keys.allSatisfy(keys.contains), fieldText.keys.allSatisfy(keys.contains) else { return false }
        for key in keys {
            state.drafts[index].node.parameters[key] = values[key]
            state.drafts[index].fieldText[key] = fieldText[key]
        }
        scheduleSave(edited: draftID)
        return true
    }
    public func setAudioDurationSeconds(_ text: String, draftID: String) {
        guard isLoaded, let index = state.drafts.firstIndex(where: { $0.id == draftID }),
              QuickAudioPresentation.form(for: state.drafts[index]) == .mrt2Text else { return }
        state.drafts[index].fieldText["quickDurationSeconds"] = text
        if let frames = QuickAudioPresentation.frames(seconds: text) {
            state.drafts[index].node.parameters["durationFrames"] = .integer(frames)
        }
        scheduleSave(edited: draftID)
    }
    public enum RetryUnavailableReason: Sendable, Equatable {
        case completed, running, pendingSave, saveIssue, workspaceUnavailable, invalidDraft
    }
    public func retryUnavailableReason(_ run: QuickRunRecord) -> RetryUnavailableReason? {
        if run.status == .completed { return .completed }
        if run.status == .running || isRunning { return .running }
        if saveIssue != nil { return .saveIssue }
        if pendingSaveRunID != nil { return .pendingSave }
        guard allowsSubmission(), isLoaded, !isArchivingDraft else { return .workspaceUnavailable }
        return Self.validationIssue(run.draft) == nil ? nil : .invalidDraft
    }
    public func canRetry(_ run: QuickRunRecord) -> Bool { retryUnavailableReason(run) == nil }
    public func setAttempts(_ count: Int, draftID: String) {
        guard (1...8).contains(count), let index = state.drafts.firstIndex(where: { $0.id == draftID }) else { return }
        state.drafts[index].attempts = count; scheduleSave(edited: draftID)
    }
    public func setDataConfiguration(_ value: WorkflowDataConfiguration?, draftID: String) {
        guard let index = state.drafts.firstIndex(where: { $0.id == draftID }) else { return }
        state.drafts[index].node.dataConfiguration = value; scheduleSave(edited: draftID)
    }
    public func setInput(_ port: String, value: WorkflowValue?, draftID: String) {
        guard isLoaded, let index = state.drafts.firstIndex(where: { $0.id == draftID }) else { return }
        state.drafts[index].inputs[port] = value; scheduleSave(edited: draftID)
    }
    /// The panel and Store can suspend while a different draft or input is selected.
    /// Commit the whole imported batch only against the state captured before opening it.
    public func commitImportedAssets(_ assets: [WorkflowAssetReference], port: WorkflowPortDefinition,
                                     draftID: String, expectedNode: WorkflowNode,
                                     expectedInputs: [String: WorkflowValue], admittedActivity: UUID? = nil) throws {
        try Task.checkCancellation()
        if let admittedActivity { try checkInputActivity(admittedActivity) }
        // Closing new admission does not revoke an already-owned import. The owner
        // cannot close its Store until this activity drains; explicit cancel revokes it.
        guard isLoaded, (admittedActivity != nil || allowsSubmission()), state.selectedDraftID == draftID,
              let index = state.drafts.firstIndex(where: { $0.id == draftID }),
              state.drafts[index].node == expectedNode,
              state.drafts[index].inputs == expectedInputs,
              WorkflowRegistry.standard.definition(for: expectedNode)?.inputs.contains(port) == true else {
            throw WorkflowIssue("输入已改变；导入的素材已保留在资料库，当前草稿未覆盖。", code: "quick.failure.inputChangedImportedAssetRetained")
        }
        guard !assets.isEmpty else { return }
        if let kind = port.assetListKind {
            guard assets.allSatisfy({ $0.kind == kind }) else {
                throw WorkflowIssue("文件已保留为素材，但不符合此输入端口。", port: port.id, code: "quick.failure.savedAssetInputPortMismatch")
            }
            var items = try Self.assetItems(from: expectedInputs[port.id], port: port)
            items += assets.map { WorkflowDataItem(value: .asset($0)) }
            let value: WorkflowValue = .data(.list(element: .asset(kind), items: items))
            _ = try port.resolveAssets(value)
            state.drafts[index].inputs[port.id] = value
        } else {
            guard assets.count == 1, let asset = assets.first, port.kinds.contains(asset.kind) else {
                throw WorkflowIssue("文件已保留为素材，但不符合此输入端口。", port: port.id, code: "quick.failure.savedAssetInputPortMismatch")
            }
            state.drafts[index].inputs[port.id] = .asset(asset)
        }
        scheduleSave(edited: draftID)
    }
    public func inputAssetItems(port: WorkflowPortDefinition, draftID: String) throws -> [WorkflowDataItem] {
        guard let draft = state.drafts.first(where: { $0.id == draftID }),
              let actual = WorkflowRegistry.standard.definition(for: draft.node)?.inputs.first(where: { $0.id == port.id }),
              actual == port, port.assetListKind != nil else {
            throw WorkflowIssue("当前草稿或输入端口已改变。", code: "quick.failure.draftOrInputPortChanged")
        }
        return try Self.assetItems(from: draft.inputs[port.id], port: port)
    }
    /// Clear only the exact input snapshot shown to the user; never repair invalid data on load.
    public func clearInputAssetList(port: WorkflowPortDefinition, draftID: String,
                                    expectedNode: WorkflowNode, expectedInputs: [String: WorkflowValue]) throws {
        guard isLoaded, state.selectedDraftID == draftID, port.assetListKind != nil,
              let index = state.drafts.firstIndex(where: { $0.id == draftID }),
              state.drafts[index].node == expectedNode,
              state.drafts[index].inputs == expectedInputs,
              expectedInputs[port.id] != nil,
              WorkflowRegistry.standard.definition(for: expectedNode)?.inputs.contains(port) == true else {
            throw WorkflowIssue("输入已改变；原有输入未清空。", port: port.id, code: "quick.failure.inputChangedOriginalRetained")
        }
        state.drafts[index].inputs[port.id] = nil
        scheduleSave(edited: draftID)
    }
    public func moveInputAsset(_ itemID: String, by offset: Int, port: WorkflowPortDefinition, draftID: String) throws {
        let index = try editableAssetListIndex(port: port, draftID: draftID)
        guard let kind = port.assetListKind, [-1, 1].contains(offset) else { return }
        var items = try Self.assetItems(from: state.drafts[index].inputs[port.id], port: port)
        guard let source = items.firstIndex(where: { $0.id == itemID }),
              items.indices.contains(source + offset) else { return }
        items.swapAt(source, source + offset)
        state.drafts[index].inputs[port.id] = .data(.list(element: .asset(kind), items: items))
        scheduleSave(edited: draftID)
    }
    public func removeInputAsset(_ itemID: String, port: WorkflowPortDefinition, draftID: String) throws {
        let index = try editableAssetListIndex(port: port, draftID: draftID)
        guard let kind = port.assetListKind else { return }
        var items = try Self.assetItems(from: state.drafts[index].inputs[port.id], port: port)
        guard let source = items.firstIndex(where: { $0.id == itemID }) else { return }
        items.remove(at: source)
        state.drafts[index].inputs[port.id] = items.isEmpty ? nil :
            .data(.list(element: .asset(kind), items: items))
        scheduleSave(edited: draftID)
    }
    private func editableAssetListIndex(port: WorkflowPortDefinition, draftID: String) throws -> Int {
        guard isLoaded, state.selectedDraftID == draftID, port.assetListKind != nil,
              let index = state.drafts.firstIndex(where: { $0.id == draftID }),
              WorkflowRegistry.standard.definition(for: state.drafts[index].node)?.inputs.contains(port) == true else {
            throw WorkflowIssue("当前草稿或输入端口已改变。", code: "quick.failure.draftOrInputPortChanged")
        }
        return index
    }
    private static func assetItems(from value: WorkflowValue?, port: WorkflowPortDefinition) throws -> [WorkflowDataItem] {
        guard let value else { return [] }
        do { _ = try port.resolveAssets(value) }
        catch {
            if case .data(.list(let element, let items)) = value {
                if items.isEmpty { throw WorkflowIssue("有序资产列表为空；请显式清空整个输入。", port: port.id, code: "quick.failure.orderedAssetListEmpty") }
                if Set(items.map(\.id)).count != items.count {
                    throw WorkflowIssue("有序资产列表包含重复项目身份；请显式清空整个输入。", port: port.id, code: "quick.failure.orderedAssetListDuplicateIdentity")
                }
                if let kind = port.assetListKind, element != .asset(kind) {
                    throw WorkflowIssue("有序资产列表的成员类型与端口不符；请显式清空整个输入。", port: port.id, code: "quick.failure.orderedAssetListPortTypeMismatch")
                }
            } else if case .data = value {
                throw WorkflowIssue("已保存的输入不是有序资产列表或单个资产；请显式清空整个输入。", port: port.id, code: "quick.failure.savedInputAssetStructureInvalid")
            }
            throw error
        }
        if case .data(.list(_, let items)) = value { return items }
        guard let asset = value.asset else { throw WorkflowIssue("输入不是资产列表。", port: port.id, code: "quick.failure.inputNotAssetList") }
        return [WorkflowDataItem(id: asset.version.uuidString, value: .asset(asset))]
    }
    // Resolve through this controller's store. A picker preference must not
    // break a tie between two installations on the canvas-to-Quick path.
    private func settingsModel(_ node: WorkflowNode, verifiedInstallations: [String: ModelID]?) throws -> String? {
        if let verifiedInstallations, verifiedInstallations.count != 1 { return nil }
        let destination = try makeServices()
        guard destination.store === store else {
            throw WorkflowIssue("Destination changed", code: "refinement.shell.targetChanged")
        }
        var query = node
        if let candidate = verifiedInstallations?.first {
            query.parameters["modelID"] = .text(candidate.key)
        }
        guard let choice = destination.selection(for: query), choice.blocker == nil,
              let id = choice.identity, let installation = choice.installation,
              WorkflowModelRoutes.draftChoice(operationID: node.operationID, modelID: id) != nil,
              WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: id) else { return nil }
        if let verifiedInstallations { return verifiedInstallations[id] == installation ? id : nil }
        return choice.source == .unique ? id : nil
    }

    @discardableResult public func useSettings(_ node: WorkflowNode, inputs: [String: WorkflowValue] = [:],
                                               verifiedInstallations: [String: ModelID]? = nil) -> Bool {
        guard acceptsSettings, let definition = WorkflowRegistry.standard.operation(node.operationID)?.definition,
              definition.modelKind != nil, WorkflowModelRoutes.offersOperation(node.operationID),
              node.parameters["modelID"] == nil || node.parameters["modelID"]?.string != nil else { return false }
        if WorkflowModelRoutes.isImage(node.operationID), !(1...8).contains(node.parameters["count"]?.integer ?? 1) {
            error = "此图像节点的候选次数不在 1–8 范围，原快速草稿未改变。"; return false
        }
        do {
            var incoming = QuickDraft(id: "", node: node, inputs: inputs)
            if WorkflowModelRoutes.isImage(node.operationID) {
                incoming.attempts = node.parameters["count"]?.integer ?? 1
                incoming.node.parameters["count"] = .integer(1)
            }
            var model = node.parameters["modelID"]?.string ?? ""
            if model.isEmpty {
                model = try settingsModel(node, verifiedInstallations: verifiedInstallations) ?? ""
                incoming.node.parameters["modelID"] = .text(model)
                if model.isEmpty {
                    try appendProjectDraft(incoming, showSingleText: true)
                    return true
                }
            }
            guard WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: model),
                  var next = selecting(operationID: node.operationID, modelID: model, preserveHistorical: true),
                  let index = next.drafts.firstIndex(where: { $0.id == next.selectedDraftID }) else { return false }
            let target = next.drafts[index]
            incoming.id = target.id
            var blank = blankDraft(definition, modelID: model, id: target.id)
            blank.node.id = target.node.id
            if !canFill(target, blank: blank) {
                try appendProjectDraft(incoming, showSingleText: true)
            } else {
                incoming.node.id = UUID()
                next.drafts[index] = incoming
                if QuickCategory.category(for: node.operationID) == .text { next.textPresentation = .single }
                try acceptSelection(next)
            }
            return true
        } catch { report(error); return false }
    }
    public struct ImageTransferReceipt: Sendable {
        public let draftID: String
        public let modelID: String
        public let created: Bool
        public let savePending: Bool
        public let installationID: ModelID?
    }
    private var imageTransfer: (receipt: ImageTransferReceipt, edit: UInt64)?
    public var lastImageTransfer: ImageTransferReceipt? {
        guard let (receipt, edit) = imageTransfer else { return nil }
        return .init(draftID: receipt.draftID, modelID: receipt.modelID, created: receipt.created,
                     savePending: persistedEditGeneration < edit, installationID: receipt.installationID)
    }

    private func recordTransfer(_ target: QuickDraft, modelID: String, created: Bool, installation: ModelID?) -> ImageTransferReceipt {
        let receipt = ImageTransferReceipt(draftID: target.id, modelID: modelID, created: created,
            savePending: hasUnwrittenChanges, installationID: installation)
        imageTransfer = (receipt, editGeneration)
        return receipt
    }

    /// The model picker for a confirmed chat transfer must not bind or publish
    /// the currently visible (possibly still unbound) canvas draft first.
    public func prepareImageTransfer(_ text: String, operationID: String,
                                     modelID: String, installation: ModelID? = nil) throws -> @MainActor () -> Bool {
        guard acceptsSettings, category == .image, !modelID.isEmpty,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              WorkflowModelRoutes.isImage(operationID),
              WorkflowModelRoutes.permitsSelection(operationID: operationID, modelID: modelID),
              let definition = WorkflowRegistry.standard.operation(operationID)?.definition,
              definition.fields.contains(where: { $0.id == "promptText" }) else {
            throw WorkflowIssue("Destination changed", code: "refinement.shell.targetChanged")
        }
        var next = state
        var candidate = blankDraft(definition, modelID: modelID, id: UUID().uuidString)
        if let original = draft, original.node.operationID == operationID {
            candidate.id = original.id
            candidate.node.id = original.node.id
        }
        if let original = draft, original.node.operationID == operationID,
           original.node.parameters["modelID"] == .text(modelID),
           let index = next.drafts.firstIndex(where: { $0.id == original.id }),
           canFill(original, blank: candidate) {
            candidate.node.parameters["promptText"] = .text(text)
            next.drafts[index] = candidate
        } else {
            candidate.node.parameters["promptText"] = .text(text)
            candidate.id = UUID().uuidString; candidate.node.id = UUID()
            next.drafts.append(candidate)
        }
        var navigation = state.navigation ?? navigationFromExistingDrafts()
        navigation.selected = .image
        navigation.lastDrafts[QuickCategory.image.rawValue] = candidate.id
        next.navigation = navigation
        next.selectedDraftID = candidate.id
        try validateSelection(next)
        try Task.checkCancellation()
        let captured = state, generation = editGeneration
        let added = candidate.id != draft?.id
        // Only this transfer can cross publication of the identical in-memory ledger.
        // A genuine edit (including edit/undo) changes generation. A flush only
        // advances the write token and revision. Revalidate at the new revision.
        return { [weak self] in
            guard let self, self.acceptsSettings, self.editGeneration == generation,
                  self.state.revision == self.diskRevision else { return false }
            var expected = captured
            expected.revision = self.diskRevision
            guard self.state == expected else { return false }
            var updated = next
            updated.revision = self.diskRevision
            do { try self.acceptSelection(updated) }
            catch { self.report(error); return false }
            _ = self.recordTransfer(candidate, modelID: modelID, created: added, installation: installation)
            return true
        }
    }

    /// Synchronous compare-and-apply. Never attach a previous draft's private
    /// images, fields or settings to the new prompt. Retry saves via flush().
    public func transferImagePrompt(_ text: String, to expected: QuickDraft, installation: ModelID? = nil) throws -> ImageTransferReceipt {
        guard allowsSubmission(), isLoaded, !isRunning, !isImporting, !switchPausesAutosave,
              saveIssue == nil, pendingSaveRunID == nil, category == .image, draft == expected,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let modelID = expected.node.parameters["modelID"]?.string, !modelID.isEmpty,
              let operation = WorkflowRegistry.standard.operation(expected.node.operationID),
              WorkflowModelRoutes.isImage(expected.node.operationID),
              WorkflowModelRoutes.permitsSelection(operationID: expected.node.operationID, modelID: modelID),
              operation.definition.fields.contains(where: { $0.id == "promptText" }) else {
            throw WorkflowIssue("Destination changed", code: "refinement.shell.targetChanged")
        }
        var fresh = blankDraft(operation.definition, modelID: modelID, id: expected.id)
        fresh.node.id = expected.node.id
        let empty = canFill(expected, blank: fresh)
        fresh.node.parameters["promptText"] = .text(text)
        let id: String
        if empty, let index = state.drafts.firstIndex(where: { $0.id == expected.id }) {
            var next = state
            next.drafts[index] = fresh
            try acceptSelection(next)
            id = expected.id
        } else {
            id = try appendProjectDraft(fresh)
        }
        fresh.id = id
        return recordTransfer(fresh, modelID: modelID, created: !empty, installation: installation)
    }

    /// Copy a project document's settings without replacing any existing Quick
    /// draft. The caller still owns source validation; this owner controls writes.
    /// A failed flush retains this one draft and uses the ordinary save retry.
    @discardableResult public func appendProjectDraft(_ source: QuickDraft) throws -> String {
        try appendProjectDraft(source, showSingleText: false)
    }
    @discardableResult private func appendProjectDraft(_ source: QuickDraft, showSingleText: Bool) throws -> String {
        guard allowsSubmission(), isLoaded, !isRunning, !isImporting, !switchPausesAutosave,
              pendingSaveRunID == nil, saveIssue == nil,
              let category = QuickCategory.category(for: source.node.operationID) else {
            throw WorkflowIssue("快速工作区已关闭或正在切换。", code: "quick.failure.workspaceClosedOrSwitching")
        }
        var copy = source
        copy.id = UUID().uuidString; copy.node.id = UUID()
        var next = state
        next.drafts.append(copy); next.selectedDraftID = copy.id
        if showSingleText && category == .text { next.textPresentation = .single }
        var navigation = next.navigation ?? navigationFromExistingDrafts()
        navigation.selected = category; navigation.lastDrafts[category.rawValue] = copy.id
        next.navigation = navigation
        try acceptSelection(next)
        return copy.id
    }
    private var editGeneration: UInt64 = 0
    private var persistedEditGeneration: UInt64 = 0
    var hasUnwrittenChanges: Bool { editGeneration != persistedEditGeneration }
    @ObservationIgnored private var switchPausesAutosave = false
    func pauseProjectSwitchAutosave() {
        switchPausesAutosave = true
        debounce?.cancel()
        debounce = nil
    }
    func waitForAdmittedWrites() async { _ = await writeTail?.result }
    func resumeProjectSwitchAutosave() {
        switchPausesAutosave = false
        if hasUnwrittenChanges { schedulePendingSave() }
    }

    @ObservationIgnored private var editedDrafts: [String: UInt64] = [:]
    private func scheduleSave(edited: String? = nil) {
        editGeneration &+= 1
        if let edited { editedDrafts[edited] = editGeneration }
        schedulePendingSave()
    }
    private func schedulePendingSave() {
        guard !switchPausesAutosave else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                self.debounce = nil
                try await self.flush()
            }
            catch is CancellationError {}
            catch {
                // flush records write failures separately. A later successful
                // autosave clears those without hiding any generation failure.
                if self?.saveIssue == nil { self?.report(error) }
            }
        }
    }
    public func flush() async throws {
        guard isLoaded else { throw WorkflowIssue(error ?? "快速记录尚未读取。", code: errorCode ?? "quick.failure.notLoaded", arguments: errorArguments) }
        debounce?.cancel(); debounce = nil
        let preceding = writeTail
        let task = Task { @MainActor [self] in
            _ = try? await preceding?.value
            if checkDraftPublication, let token = writeToken {
                let confirmed = try await store.confirmDraftPublication(token)
                writeToken = confirmed
                diskRevision = confirmed.revision
                state.revision = confirmed.revision
                checkDraftPublication = false
            }
            let generation = editGeneration
            var value = state
            guard diskRevision < UInt64.max else { throw WorkflowIssue("快速记录版本已达上限。", code: "quick.failure.recordRevisionLimit") }
            value.revision = diskRevision + 1
            guard let writeToken else { throw WorkflowIssue("快速记录没有有效的保存身份。", code: "quick.failure.recordSaveIdentityInvalid") }
            let saved: QuickCreationWriteToken
            do {
                saved = try await store.saveQuickCreationState(value, expectedRevision: diskRevision,
                                                               token: writeToken, skipUnchanged: true)
            } catch {
                // Also cover an ordinary rename whose durability check failed
                // before the next edit made the live ledger too large to write.
                checkDraftPublication = true
                reportSave(error)
                throw error
            }
            self.writeToken = saved
            persistedEditGeneration = generation
            diskRevision = saved.revision; state.revision = saved.revision; saveIssue = nil
        }
        writeTail = task
        do { try await task.value } catch {
            if writeTail == task && saveIssue == nil { reportSave(error) }
            throw error
        }
    }
    public func start() {
        guard canStart, let source = draft, (1...8).contains(source.attempts) else { return }
        do { launch(try Self.captureNewAttempts(source, nextSeed: { UInt64.random(in: .min ... .max) })) }
        catch { self.report(error) }
    }
    /// Only a fresh explicit submission draws randomness. Retry and save recovery
    /// use the captured draft already persisted by launch, never this function.
    static func captureNewAttempts(_ source: QuickDraft, nextSeed: () -> UInt64) throws -> [QuickDraft] {
        guard (1...8).contains(source.attempts) else { throw WorkflowIssue("快速生成一次支持 1–8 次独立尝试。", code: "quick.failure.independentAttemptCountLimit") }
        var attempts: [QuickDraft] = []
        let random = WorkflowModelRoutes.isImage(source.node.operationID) && source.node.parameters["randomSeed"]?.flag == true
        let base = random ? nextSeed() : nil
        // Separate requests, never multiply the image operation's internal batch count.
        for offset in 0..<source.attempts {
            var captured = source
            if WorkflowModelRoutes.isImage(captured.node.operationID) { captured.node.parameters["count"] = .integer(1) }
            if let base {
                captured.node.parameters["seed"] = .text(String(base &+ UInt64(offset)))
                captured.node.parameters["randomSeed"] = .flag(false)
            } else if offset > 0, let raw = captured.node.parameters["seed"]?.string, let seed = UInt64(raw) {
                let (next, overflow) = seed.addingReportingOverflow(UInt64(offset))
                guard !overflow else { throw WorkflowIssue("独立尝试的种子超出范围，请减少次数或调整种子。", code: "quick.failure.independentAttemptSeedOutOfRange") }
                captured.node.parameters["seed"] = .text(String(next))
            }
            attempts.append(captured)
        }
        return attempts
    }
    /// Explicitly rerun one failed attempt's frozen inputs, without replacing its prior evidence.
    public func archiveRun(_ id: UUID, to destination: URL,
                           confirmRemoval: @MainActor () async -> Bool) async throws {
        guard !isRunning, !isImporting, pendingSaveRunID == nil else {
            throw WorkflowIssue("Quick Generation is busy.", code: "quick.failure.importRunOrSavePending")
        }
        let activity = try beginInputActivity()
        isArchivingDraft = true
        let edit = editGeneration, resumeSave = debounce != nil
        debounce?.cancel()
        debounce = nil
        defer {
            isArchivingDraft = false
            endInputActivity(activity)
            if resumeSave, editGeneration == edit, hasUnwrittenChanges { schedulePendingSave() }
        }
        await waitForAdmittedWrites()
        let captured = state
        func check() throws {
            try checkInputActivity(activity)
            guard isLoaded, !switchPausesAutosave, !isRunning, pendingSaveRunID == nil, allowsSubmission(),
                  saveIssue == nil || saveIssueCode == "project.failure.quickRecordSizeLimit",
                  editGeneration == edit, state == captured else { throw ProjectStoreError.externalModification }
        }
        try check()
        guard let token = writeToken, token.revision == captured.revision,
              let run = captured.runs.first(where: { $0.id == id }), run.status != .running else {
            throw ProjectStoreError.externalModification
        }
        let fits = (try? captured.checkedPublication()) != nil
        let plan = fits ? try await store.backupPlan() : nil
        var portable = captured
        let archive: ProjectBackupPlan
        // When the complete ledger no longer fits, preserve the selected
        // run and its retry lineage, without changing the live ledger.
        if plan?.missing.isEmpty != true {
            var ids: Set<UUID> = [id]
            var previous = run.retryOf
            while let parent = previous, ids.insert(parent).inserted {
                previous = captured.runs.first(where: { $0.id == parent })?.retryOf
            }
            portable.runs.removeAll { !ids.contains($0.id) }
            // The retry records already carry their frozen inputs. Keep one
            // editable draft in the rescue copy, never trim the live project.
            portable.drafts = [run.draft]
            portable.selectedDraftID = run.draft.id
            portable.navigation = nil
            archive = try await store.quickRunBackupPlan(portable, token: token)
        } else if let plan {
            try portable.validate()
            let data = try portable.checkedPublication()
            let path = "quick-creation.json"
            var files = plan.files.filter { $0.relativePath != path }
            files.append(.init(relativePath: path, sourceURL: nil, data: data,
                               sha256: AssetLocationFiles.hash(data), byteCount: UInt64(data.count)))
            archive = ProjectBackupPlan(projectID: plan.projectID, revision: plan.revision,
                files: files, modelDependencies: plan.modelDependencies, missing: plan.missing)
        } else { throw ProjectStoreError.externalModification }
        try check()
        let receipt = try await ProjectBackup.create(archive, at: destination)
        let seal = try await ProjectBackup.verifyRecovery(at: destination, id: receipt.id, plan: archive)
        try check()
        guard !captured.runs.contains(where: { $0.retryOf == id }), await confirmRemoval() else { return }
        try check()
        guard try await ProjectBackup.verifyRecovery(at: destination, id: receipt.id, plan: archive) == seal else {
            throw ProjectStoreError.externalModification
        }
        try check()
        var reduced = captured
        reduced.runs.removeAll { $0.id == id }
        guard reduced.revision < UInt64.max else { throw ProjectStoreError.externalModification }
        reduced.revision += 1
        _ = try reduced.checkedPublication()
        let retirement = ProjectStore.HistoryRetirement(plan: archive, destination: destination, seal: seal)
        let preceding = writeTail
        let publication = Task { @MainActor [self, reduced] in
            _ = await preceding?.result
            try check()
            let saved: QuickCreationWriteToken
            do {
                saved = try await store.saveQuickCreationState(reduced, expectedRevision: token.revision,
                                                                token: token, retiring: retirement)
            } catch let failure as ProjectStore.UnconfirmedRetirement {
                checkDraftPublication = true
                reportSave(failure.cause)
                throw failure.cause
            }
            writeToken = saved
            diskRevision = saved.revision
            do { try check() }
            catch {
                // Serialize a late edit against our publication, retaining the run.
                state.revision = saved.revision
                scheduleSave()
                throw error
            }
            state = reduced
            persistedEditGeneration = edit
            saveIssue = nil
            if errorCode == "project.failure.quickRecordSizeLimit" { error = nil }
        }
        // A declined or failed retirement is not a failed input save. Later
        // launches must drain this write without inheriting its operation error.
        archivePublication = publication
        defer { archivePublication = nil }
        writeTail = Task { @MainActor in _ = await publication.result }
        try await withTaskCancellationHandler {
            try await publication.value
        } onCancel: { publication.cancel() }
    }

    public func retryAttempt(_ id: UUID) {
        guard allowsSubmission(), isLoaded, !isRunning, saveIssue == nil, pendingSaveRunID == nil,
              let previous = state.runs.first(where: { $0.id == id }),
              canRetry(previous) else { return }
        var captured = previous.draft; captured.attempts = 1
        // A failed retry may have stopped before producing execution records.
        // Preserve the original evidence across such retries, even in old projects.
        var cursor: QuickRunRecord? = previous
        var seen = Set<UUID>(), originals = [ModelReference]()
        var pinned: UUID?
        while let run = cursor, seen.insert(run.id).inserted {
            if let id = run.installationID { pinned = id; break }
            originals.append(contentsOf: (run.executionRecords ?? []).map(\.model))
            guard let parent = run.retryOf else { break }
            cursor = state.runs.first { $0.id == parent }
        }
        launch([captured], retryOf: id, originalInstallation: pinned, originals: originals)
    }
    private func prepareAttempt(_ id: UUID) {
        activeRunID = id
        executionActivity = nil
        error = nil // The preceding attempt retains its own issue and published results.
        progressPresentation = .init("quick.savingInputs")
        phase = "正在保存输入…"
    }
    private func launch(_ attempts: [QuickDraft], retryOf: UUID? = nil, originalInstallation: UUID? = nil,
                        originals: [ModelReference] = []) {
        guard !attempts.isEmpty else { return }
        if let issue = attempts.compactMap({ Self.validationIssue($0) }).first { report(issue); return }
        // Freeze once per explicit batch, before the first asynchronous save.
        // Retry never substitutes the current preference for a missing old ID.
        let firstService = Result { try makeServices() }
        let installationID = retryOf == nil
            ? (try? firstService.get().capturedInstallation(for: attempts[0].node)?.rawValue)
            : originalInstallation
        let batch = UUID(), firstID = UUID()
        isRunning = true; streamingText = ""
        prepareAttempt(firstID)
        runTask = Task { [self] in
            defer {
                isRunning = false; activeRunID = nil; streamingText = ""
                if progressPresentation?.code == "quick.cancelling" || progressPresentation?.code == "quick.savingInputs" {
                    phase = ""; progressPresentation = nil
                }
                isCancelling = false; stopSignal = nil
                if pendingSaveRunID == nil { services = nil }
                runTask = nil
            }
            for (offset, captured) in attempts.enumerated() {
                // Preserve an explicit cancelled first attempt even if cancelled before admission.
                if offset > 0 && isCancelling { break }
                let id = offset == 0 ? firstID : UUID()
                if offset > 0 { prepareAttempt(id) }
                // Drain queued writes before computing the next revision (9 → 10).
                // No suspension between this check and enqueuing the input save.
                if let pending = writeTail {
                    do { try await pending.value } catch { reportSave(error); return }
                }
                // Closing blocks new submissions, not an already accepted batch.
                // Keep checking its original store until wait/cancel has drained.
                guard ownsAdmittedBatch(), isLoaded, saveIssue == nil else { return }
                if offset > 0 && isCancelling { break }
                let next = QuickRunRecord(id: id, draft: captured, createdAt: Date(), batchID: batch,
                    attemptIndex: offset + 1, retryOf: retryOf, installationID: installationID, status: .running, outputs: [:], candidates: [], issue: nil)
                do {
                    var candidate = state
                    guard diskRevision < UInt64.max else {
                        throw WorkflowIssue("快速记录版本已达上限。", code: "quick.failure.recordRevisionLimit")
                    }
                    candidate.revision = diskRevision + 1
                    candidate.runs.append(next)
                    _ = try candidate.checkedPublication()
                    try candidate.validate()
                    // Always leave room for a minimal terminal record, including
                    // the exact cold-open interruption and next revision.
                    guard candidate.revision < UInt64.max else {
                        throw WorkflowIssue("Revision limit.", code: "quick.failure.recordRevisionLimit")
                    }
                    let last = candidate.runs.count - 1
                    candidate.revision += 1
                    candidate.runs[last].status = .interrupted
                    candidate.runs[last].issue = "上次运行中断；已保存的结果仍保留，不会自动重跑。"
                    candidate.runs[last].issueCode = "quick.failure.interrupted"
                    if offset == 0, attempts.count > 1 {
                        // Admit the entire known input batch before submitting even the first item.
                        // Output bytes cannot be predicted. Keep the per-item publication checks.
                        for (index, draft) in attempts.enumerated().dropFirst() {
                            guard candidate.revision <= UInt64.max - 2 else {
                                throw WorkflowIssue("Revision limit.", code: "quick.failure.recordRevisionLimit")
                            }
                            candidate.revision += 2
                            var reserve = QuickRunRecord(id: UUID(), draft: draft, createdAt: next.createdAt,
                                batchID: batch, attemptIndex: index + 1, retryOf: retryOf, installationID: installationID, status: .interrupted,
                                outputs: [:], candidates: [], issue: candidate.runs[last].issue)
                            reserve.issueCode = candidate.runs[last].issueCode
                            candidate.runs.append(reserve)
                        }
                    }
                    _ = try candidate.checkedPublication()
                } catch {
                    report(error)
                    phase = ""; progressPresentation = nil
                    return
                }
                presentedLanguageResult = nil; presentedLanguageRunID = id
                state.runs.append(next)
            do {
                try await flush()
                if isCancelling { throw CancellationError() }
                let service = try offset == 0 ? firstService.get() : makeServices(); services = service; executionActivity = service.activity
                service.progress = { [weak self] text in
                    guard let self, self.executingRunID == id, !self.isCancelling else { return }
                    self.phase = text; self.progressPresentation = nil
                }
                service.progressEvent = { [weak self] message in
                    guard let self, self.executingRunID == id,
                          !self.isCancelling || ["phase.releasing", "savingResult"].contains(message.code) else { return }
                    self.progressPresentation = message
                }
                service.languagePreviewChanged = { [weak self] stepID, text in
                    guard let self, self.isRunning, self.activeRunID == id, stepID == id else { return }
                    self.streamingText = text
                }
                service.languageRetryStarted = { [weak self] stepID in
                    guard let self, self.activeRunID == id, stepID == id,
                          let index = self.state.runs.firstIndex(where: { $0.id == id }) else { return }
                    self.presentedLanguageResult = nil
                    self.state.runs[index].languageEnd = nil
                }
                service.languageContentChanged = { [weak self] stepID, content in
                    guard let self, self.activeRunID == id, stepID == id,
                          let index = self.state.runs.firstIndex(where: { $0.id == id }) else { return }
                    self.presentedLanguageRunID = id; self.presentedLanguageResult = content
                    self.state.runs[index].languageEnd = content.end
                }
                service.candidatesChanged = { [weak self, weak service] stepID, candidates in
                    guard let self, let service, stepID == id,
                          self.executingRunID == id || (self.isRunning && self.pendingSaveRunID == id && self.activeRunID == nil),
                          let index = self.state.runs.firstIndex(where: { $0.id == id }) else { return }
                    self.state.runs[index].executionRecords = (self.state.runs[index].executionRecords ?? [])
                        .mergingExecutionRecords(service.executionRecords(for: id))
                    self.state.runs[index].candidates = candidates; try await self.flush()
                }
                try service.beginQuickPlan(node: captured.node, installationID: installationID, originals: originals)
                executingRunID = id
                let result = try await service.executeCall(.init(node: captured.node, stepID: id, inputs: captured.inputs))
                executingRunID = nil
                guard let index = state.runs.firstIndex(where: { $0.id == id }) else { throw WorkflowIssue("运行记录丢失。", code: "quick.failure.runRecordMissing") }
                state.runs[index].executionRecords = service.executionRecords(for: id)
                switch result {
                case .outputs(let values): state.runs[index].outputs = values
                default: throw WorkflowIssue("此模型操作需要工作流中的人工任务，请在画布运行。", code: "quick.failure.modelOperationRequiresWorkflowHumanTask")
                }
                updateOutcome(at: index); phase = "运行已结束"; progressPresentation = .init("quick.ended")
                do { try await flush() } catch { self.report(WorkflowIssue("结果已产生，记录待保存：" + error.localizedDescription, code: "quick.failure.resultSavePending", arguments: WorkflowIssue.causeArguments(for: error))) }
            } catch {
                executingRunID = nil
                if services?.hasPendingSaves == true { pendingSaveRunID = id }
                if let index = state.runs.firstIndex(where: { $0.id == id }) {
                    state.runs[index].executionRecords = services?.executionRecords(for: id)
                    if let candidates = services?.retainedCandidates(stepID: id) { state.runs[index].candidates = candidates }
                    let published = (try? await store.workflowAssets(forStepID: id)) ?? []
                    for reference in published where !state.runs[index].outputs.values.contains(where: { $0.asset == reference }) {
                        state.runs[index].outputs["preserved-" + reference.assetID.uuidString] = .asset(reference)
                    }
                    state.runs[index].languageEnd = (error as? WorkflowOutputValidationFailure)?.end ?? services?.retainedLanguageContent(stepID: id)?.end
                    state.runs[index].status = (error is CancellationError || state.runs[index].languageEnd?.cause == .stopped) ? .cancelled : .failed
                    state.runs[index].retainFailure(error)
                }
                self.report(error)
                if let specialized = LowMemoryExecutionPresentation.nonExecutionCode(services?.executionRecords(for: id)) ?? (error as? WorkflowOutputValidationFailure)?.end.noticeKey(reasoningOnly: services?.retainedLanguageContent(stepID: id)?.reasoningOnly == true) {
                    if !(error is WorkflowImageHistoryFailure) { errorCode = specialized; errorArguments = [:] }
                }
                phase = "运行已结束"; progressPresentation = .init("quick.ended")
                do { try await flush() } catch {
                    // Keep both failures. Preserve specific storage codes from flush,
                    // and supply the localized save context for unclassified errors.
                    if saveIssueCode == nil {
                        reportSave(WorkflowIssue(error.localizedDescription, code: "quick.failure.stateSavePending",
                                                 arguments: WorkflowIssue.causeArguments(for: error)))
                    }
                    return
                }
                if let end = (error as? WorkflowOutputValidationFailure)?.end ?? services?.retainedLanguageContent(stepID: id)?.end,
                   end.cause == .pressureStopped || end.inspectionOnly { return }
                // A terminal runtime fault is authoritative even during cancellation.
                // Do not launch the next frozen attempt in a compromised session.
                if let failure = (error as? InferenceFailure) ?? (error as? WorkflowImageHistoryFailure)?.failure {
                    switch failure {
                    case .memoryPressureStopped, .inputIntegrityChanged, .resourceCleanupUnconfirmed: return
                    default: break
                    }
                }
            }
                if pendingSaveRunID != nil || saveIssue != nil { break }
                services = nil
            }
        }
    }
    @discardableResult public func requestStop(for requestID: UUID) -> Bool {
        guard activeRunID == requestID, !isCancelling else { return false }
        isCancelling = true
        if !["quick.ended", "savingResult", "phase.releasing"].contains(progressPresentation?.code ?? ""),
           executionPhase != "releasing" {
            phase = "正在取消并释放资源…"; progressPresentation = .init("quick.cancelling")
        }
        if executingRunID == requestID, let services {
            stopSignal = Task { [weak self] in
                guard self?.executingRunID == requestID else { return }
                await services.cancel()
            }
        }
        return true
    }
    public func cancel() async {
        cancelledInputActivities.formUnion(inputActivities)
        archivePublication?.cancel()
        let task = runTask
        if let id = activeRunID { requestStop(for: id) }
        // Join the captured batch even if its last service finishes while cancel suspends.
        await stopSignal?.value
        await task?.value
        if isImporting { await withCheckedContinuation { inputDrainWaiters.append($0) } }
    }
    private func updateOutcome(at index: Int) {
        let candidates = state.runs[index].outputs.values.flatMap(\.candidates)
        state.runs[index].candidates = candidates
        let failures = candidates.compactMap(\.error)
        state.runs[index].status = failures.isEmpty ? .completed : (candidates.contains { $0.asset != nil } ? .partial : .failed)
        state.runs[index].issue = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }
    public func retrySave() async {
        guard !isRunning else { return }
        do {
            if let id = pendingSaveRunID, let services, let index = state.runs.firstIndex(where: { $0.id == id }) {
                isRunning = true
                defer { isRunning = false }
                let draft = state.runs[index].draft
                let values = try await services.retryQuickPublications(.init(node: draft.node, stepID: id, inputs: draft.inputs))
                state.runs[index].outputs = values; updateOutcome(at: index)
                pendingSaveRunID = nil; self.services = nil
            }
            try await flush(); error = nil
        } catch {
            if pendingSaveRunID == nil, saveIssue != nil { return }
            if let id = pendingSaveRunID, let index = state.runs.firstIndex(where: { $0.id == id }), services?.hasPendingSaves == false {
                for ref in (try? await store.workflowAssets(forStepID: id)) ?? [] { state.runs[index].outputs["preserved-" + ref.assetID.uuidString] = .asset(ref) }
                if let failure = error as? WorkflowOutputValidationFailure { state.runs[index].languageEnd = failure.end }
                state.runs[index].status = state.runs[index].languageEnd?.cause == .stopped ? .cancelled : .failed; state.runs[index].retainFailure(error)
                pendingSaveRunID = nil; services = nil
                do { try await flush() } catch { reportSave(error) }
            }
            self.report(error)
        }
    }
    public func waitForCompletion() async {
        await runTask?.value
        if isImporting { await withCheckedContinuation { inputDrainWaiters.append($0) } }
    }
    public func prepareForTermination(discardEdits: Bool = false) async throws {
        // A rejected sidecar is read-only: no edits were admitted and its bytes must remain intact.
        guard isLoaded else { return }
        guard !isRunning, !isImporting, pendingSaveRunID == nil else { throw WorkflowIssue("快速生成仍有导入、运行或待保存结果。", code: "quick.failure.importRunOrSavePending") }
        if !discardEdits { try await flush() }
    }
}

extension QuickGenerationController {
    /// A size failure also blocks normal draft selection. Allow only navigation
    /// to an existing draft for correction, keeping the unsaved ledger intact.
    public func editDraftAfterSizeFailure(_ chosen: QuickDraft) throws {
        guard isLoaded, allowsSubmission(), !switchPausesAutosave, !isRunning, !isImporting,
              pendingSaveRunID == nil, saveIssueCode == "project.failure.quickRecordSizeLimit",
              let category = QuickCategory.category(for: chosen.node.operationID),
              let live = state.drafts.first(where: { $0.id == chosen.id }),
              try live.matchesArchiveSelection(chosen) else { throw ProjectStoreError.externalModification }
        var navigation = state.navigation ?? navigationFromExistingDrafts()
        navigation.selected = category
        navigation.lastDrafts[category.rawValue] = chosen.id
        var next = state
        next.navigation = navigation
        next.selectedDraftID = chosen.id
        if category == .text { next.textPresentation = .single }
        try next.validate()
        state = next
        scheduleSave()
    }

    /// Each additional file requires another explicit choice. Only the final,
    /// size-checked proposal can be confirmed and published, in one write.
    @discardableResult
    public func archiveDraft(_ chosen: QuickDraft, to destination: URL,
                             isCurrent: @escaping @MainActor () -> Bool = { true },
                             nextDraft: @MainActor ([QuickDraft]) async -> (QuickDraft, URL)? = { _ in nil },
                             confirmRemoval: @MainActor () async -> Bool) async throws -> QuickDraftArchiveResult {
        guard !isRunning, !isImporting, pendingSaveRunID == nil else {
            throw WorkflowIssue("Quick Generation is busy.", code: "quick.failure.importRunOrSavePending")
        }
        let activity = try beginInputActivity()
        isArchivingDraft = true
        let edit = editGeneration
        let resumeSave = debounce != nil
        debounce?.cancel()
        debounce = nil
        defer {
            isArchivingDraft = false
            endInputActivity(activity)
            if resumeSave, editGeneration == edit, hasUnwrittenChanges { schedulePendingSave() }
        }
        await waitForAdmittedWrites()
        let captured = state
        func check() throws {
            try checkInputActivity(activity)
            if let saveIssue, saveIssueCode != "project.failure.quickRecordSizeLimit" {
                throw WorkflowIssue(saveIssue, code: saveIssueCode, arguments: saveIssueArguments)
            }
            guard isCurrent(), allowsSubmission(), !switchPausesAutosave, !isRunning,
                  inputActivities.count == 1, pendingSaveRunID == nil,
                  editGeneration == edit, state == captured else { throw ProjectStoreError.externalModification }
        }
        try check()
        guard let token = writeToken, token.revision == captured.revision else {
            throw ProjectStoreError.externalModification
        }
        var remaining = captured
        var selection = (chosen, destination)
        var verified = [VerifiedQuickDraftArchive]()
        while true {
            let (draft, target) = selection
            let archive = try await store.draftArchive(draft, from: remaining, at: target, token: token)
            try check()
            let receipt = try await ProjectBackup.create(archive.plan, at: target)
            let seal = try await ProjectBackup.verifyRecovery(at: target, id: receipt.id, plan: archive.plan)
            try check()
            guard let removal = archive.removal else { return .filesOnly(target) }
            verified.append(.init(destination: target, plan: archive.plan, pointer: removal.pointer,
                                  id: receipt.id, seal: seal))
            remaining = removal.remaining
            if removal.fits { break }
            guard !remaining.drafts.isEmpty, let next = await nextDraft(remaining.drafts) else {
                return .needsMoreSpace
            }
            try check()
            selection = next
        }
        let archives = verified, reduced = remaining
        guard await confirmRemoval() else { return .kept }
        try check()
        for archive in archives {
            guard try await ProjectBackup.verifyRecovery(at: archive.destination, id: archive.id,
                                                         plan: archive.plan) == archive.seal else {
                throw ProjectStoreError.externalModification
            }
            try check()
        }
        let preceding = writeTail
        let publication = Task { @MainActor [self] in
            _ = await preceding?.result
            try check()
            let saved: QuickCreationWriteToken
            do {
                saved = try await store.commitDraftRemoval(reduced, token: token, archives: archives)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Retry Save must retry the retained live state, even if the
                // store reported a durability failure after publishing.
                checkDraftPublication = true
                reportSave(error)
                throw error
            }
            writeToken = saved
            diskRevision = saved.revision
            // An edit admitted during disk I/O owns the live state. Preserve
            // it, including the draft, and save against the new disk token.
            guard editGeneration == edit, state == captured else {
                state.revision = saved.revision
                scheduleSave()
                throw ProjectStoreError.externalModification
            }
            state = reduced
            let retained = Set(reduced.drafts.map(\.id))
            editedDrafts = editedDrafts.filter { retained.contains($0.key) }
            persistedEditGeneration = edit
            saveIssue = nil
            if errorCode == "project.failure.quickRecordSizeLimit" { error = nil }
        }
        archivePublication = publication
        defer { archivePublication = nil }
        writeTail = Task { @MainActor in _ = await publication.result }
        try await withTaskCancellationHandler {
            try await publication.value
        } onCancel: { publication.cancel() }
        return .removed
    }
}
