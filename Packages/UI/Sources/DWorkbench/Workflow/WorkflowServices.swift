import DInference
import Darwin
import Foundation
import ImageIO

/// Concrete application operations share the existing Store and runtime. No view or global selected document is consulted.
@MainActor public final class WorkflowServices: WorkflowOperationServices {
    private let creationText: @MainActor (String, String) -> String
    public let store: ProjectStore
    private let session: WorkbenchSession
    var nodeBudgetBytes: UInt64 { session.defaultMemoryBudgetBytes }
    private let resolveModel: @MainActor (WorkflowModelKind, String) async throws -> WorkflowModelBinding
    private let lookup: (@MainActor (String, String?) -> WorkflowModelResolution)?
    private let defaultIdentity: @MainActor (WorkflowModelKind) -> String
    private let registry: WorkflowRegistry
    private var bindings: [UUID: WorkflowModelBinding] = [:]
    // A pressure retry can start with the same request ID while a poll is suspended.
    private var requestRevision = 0
    private var activeRun: InferenceRun? { didSet { requestRevision += 1 } }
    private var pressureRetryToken: UUID?
    private var recordedExecutionStep: UUID?
    private var recordedExecutions: [InferenceExecutionRecord] = []
    public func executionRecords(for stepID: UUID) -> [InferenceExecutionRecord] {
        recordedExecutionStep == stepID ? recordedExecutions : []
    }
    private func retainExecutionRecord(_ run: InferenceRun) async {
        guard let record = await run.executionRecord() else { return }
        if let index = recordedExecutions.firstIndex(where: { $0.submissionID == record.submissionID }) {
            recordedExecutions[index] = record
        } else { recordedExecutions.append(record) }
    }
    private var languageCallActive = false
    private var admissionStarted = false
    private var backgroundLanguageAdmission = false
    /// Configure a fresh auxiliary service once. This does not change the shared engine.
    public func useBackgroundLanguageAdmission() throws {
        guard !admissionStarted else { throw DIssue("Admission is already fixed for this service.", code: "workflow.validation.serviceAdmissionAlreadyFixed") }
        backgroundLanguageAdmission = true
    }
    private var activeOperation: Task<WorkflowOperationResult, Error>?
    private var textSession: TextDraftSession?
    private var languagePreview = ""
    public var streamedTextCharacterCount: Int { textSession?.partialText.count ?? languagePreview.count }
    public private(set) var cancelled = false
    public var progress: @MainActor (String) -> Void = { _ in }
    public var progressEvent: @MainActor (WorkflowProgressMessage) -> Void = { _ in }
    public let activity = WorkflowCallActivityState()
    private func reportProgress(_ text: String) { activity.update(progress: text); progress(text) }
    private func reportProgress(_ message: WorkflowProgressMessage) {
        // Preserve the original numeric callback for stream observers.
        let raw = message.code == "candidateProgress" ? "" : message.steps ?? ""
        activity.update(progress: raw, message: message)
        progress(raw)
        progressEvent(message)
    }
    private func reportGeneration(_ message: WorkflowProgressMessage, requestID: UUID) {
        guard !cancelled, !Task.isCancelled, activeRun?.id == requestID,
              let current = activity.current, current.requestID == requestID, !current.finished,
              !["cancelling", "releasing", "saving"].contains(current.stage),
              current.message?.code != "savingResult" else { return }
        reportProgress(message.applyingMemoryPolicy(current.phase))
    }
    private func refreshActivity(_ status: WorkbenchRuntimeStatus, request: UUID) {
        guard let current = activity.current, !current.finished,
              !["cancelling", "releasing", "saving"].contains(current.phase) else { return }
        let phase = status.phaseCode(for: request)
        activity.update(requestID: request, phase: phase)
        activity.observe(status, requestID: request)
        // A generic runtime poll can change the memory badge, but cannot
        // replace a structured event with a raw label or erase its counters.
        guard let updated = activity.current else { return }
        let detail = updated.message
        let hasGeneration = detail?.isVideoPhase == true || detail?.steps != nil
        // A queue snapshot taken before the first output can arrive after it.
        // Retain that output while showing queue status until the next poll.
        let superseded = ["cancelling", "releasing", "saving"].contains(updated.stage) ||
            (detail?.isVideoPhase != true && ["loadingVAE", "decoding", "publishing"].contains(updated.stage))
        if hasGeneration, let detail, !superseded {
            let display = detail.applyingMemoryPolicy(updated.phase)
            if display != detail { reportProgress(display) }
        } else if let phase, phase != current.phase || hasGeneration {
            reportProgress(.init("phase." + phase))
        } else if phase == nil, let raw = status.phase(for: request), raw != current.progress {
            reportProgress(raw)
        }
    }
    private func activityBridge() -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let request = self.activeRun?.id ?? self.textSession?.activeRequestID
                let revision = self.requestRevision
                let call = self.activity.current?.stepID
                let status = await self.session.status()
                guard !Task.isCancelled else { return }
                guard revision == self.requestRevision, call == self.activity.current?.stepID,
                      request == (self.activeRun?.id ?? self.textSession?.activeRequestID) else { continue }
                self.activity.update()
                if let request { self.refreshActivity(status, request: request) }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
    }
    /// Only the latest call is retained; pending bytes remain owned by Publication.
    private var lastLanguageContent: (id: UUID, content: WorkflowLanguageContent)?
    public func retainedLanguageContent(stepID: UUID) -> WorkflowLanguageContent? {
        lastLanguageContent?.id == stepID ? lastLanguageContent?.content : nil
    }
    public var languageContentChanged: @MainActor (UUID, WorkflowLanguageContent) -> Void = { _, _ in }
    /// Cumulative text from the independent reasoning channel, for live display only.
    public var languageThoughtPreviewChanged: @MainActor (UUID, String) -> Void = { _, _ in }
    /// A stage transition, never the private reasoning text or an estimated token count.
    public var languageReasoningChanged: @MainActor (UUID, Bool) -> Void = { _, _ in }
    public var languagePreviewChanged: @MainActor (UUID, String) -> Void = { _, _ in }
    public var languageRetryStarted: @MainActor (UUID) -> Void = { _ in }
    public var candidatesChanged: @MainActor (UUID, [WorkflowCandidate]) async throws -> Void = { _, _ in }
    public var destination: URL? {
        didSet { destinationIdentity = destination.flatMap { try? WorkflowDirectoryIdentity.read($0) } }
    }
    // Pin the identity authorized by the caller across any path replacement.
    func bindDestination(_ url: URL, identity: String) {
        destination = url
        destinationIdentity = identity
    }
    private(set) var destinationIdentity: String?
    private var capturedDestination: String?
    private var requiresCapturedDestination = false
    private var confirmedExportStep: UUID?
    // nil: live request. Empty: frozen plan without recorded installation IDs.
    private var capturedInstallations: [String: UUID]?
    private var legacyReferences = [String: [ModelReference]]()
    private let installationBookmark: @MainActor (String) -> ModelID?
    private struct Publication {
        let id: UUID; var data: Data; let mediaType: String; let metadata: MediaMetadata
        let parents: [WorkflowAssetReference]; let request: InferenceRequest?; let details: [String: String]
        var languageContent: WorkflowLanguageContent? = nil
        var taskName: String? = nil
        var generatedPrompt: String? {
            switch request?.input {
            case .image(let input): input.prompt
            case .audio(let input): input.prompt
            case .video(let input): input.prompt
            case .text, .declared: taskName
            default: nil
            }
        }
    }
    private var pending: [UUID: Publication] = [:]
    struct PendingChatPublication: Sendable, Equatable {
        let stepID: UUID
        let requestID: UUID
        let assetID: UUID
        let sha256: String
    }

    /// Read only the original encoded publication. Re-encoding a response can
    /// change its digest. A staged file alone is not proof of publication.
    func pendingChatPublication(for attempt: ChatAttempt) -> PendingChatPublication? {
        guard pending.count == 1, let item = pending[attempt.id],
              let context = publicationContexts[attempt.id], context.stepID == attempt.id,
              context.address == nil, context.graphID == nil,
              context.node == attempt.node, context.inputs == attempt.inputs,
              item.mediaType == WorkflowTextResponseFile.mediaType, !item.data.isEmpty,
              let request = item.request, let content = item.languageContent,
              content.rawText.utf8.elementsEqual(attempt.rawText.utf8),
              content.response == attempt.response, content.end == attempt.languageEnd else { return nil }
        return .init(stepID: attempt.id, requestID: request.id, assetID: item.id,
                     sha256: AssetLocationFiles.hash(item.data))
    }
    // Bounded transaction fault injection for tests; ordinary callers leave it nil.
    var publicationCheckpoint: (@Sendable (WorkflowStoreCheckpoint) throws -> Void)?
    private var publicationContexts: [UUID: WorkflowExecutionContext] = [:]
    public func retainedPublicationContext(stepID: UUID) -> WorkflowExecutionContext? { publicationContexts[stepID] }
    public func hasPendingPublication(stepID: UUID) -> Bool {
        pending[stepID] != nil || candidateProgress[stepID]?.contains { pending[$0.attemptID] != nil } == true
    }
    public func acknowledgePublication(stepID: UUID) {
        guard !hasPendingPublication(stepID: stepID) else { return }
        publicationContexts.removeValue(forKey: stepID)
        candidateProgress.removeValue(forKey: stepID); imageCallOwners.removeValue(forKey: stepID)
    }
    /// Publish retained bytes for the exact original Call. Never resolve a model or execute an operation.
    public func retryWorkflowPublications(_ context: WorkflowExecutionContext) async throws -> [String: WorkflowValue] {
        guard let original = publicationContexts[context.stepID], original.node == context.node,
              original.inputs == context.inputs, original.address == context.address, original.graphID == context.graphID,
              context.address != nil, context.graphID != nil, hasPendingPublication(stepID: context.stepID),
              let definition = registry.operation(context.node.operationID)?.definition else {
            throw DIssue("没有属于此冻结调用的待保存内容。", code: "workflow.issue.noFrozenCallSave")
        }
        if registry.operation(context.node.operationID)?.definition.usesImageCandidates == true {
            let project = await store.snapshot()
            guard let owner = imageCallOwners[context.stepID], owner.projectID == project.id,
                  owner.instanceID == project.effectiveInstanceID, owner.node == context.node,
                  owner.inputs == context.inputs, owner.address == context.address, owner.graphID == context.graphID,
                  candidateProgress[context.stepID]?.allSatisfy({ pending[$0.attemptID] == nil || imageCandidateParents[$0.attemptID] == context.stepID }) == true else {
                throw DIssue("候选保存所有者已改变。", code: "workflow.issue.candidateSaveOwnerChanged")
            }
            return try await retryQuickPublications(context)
        }
        if WorkflowModelRoutes.isLanguage(context.node.operationID) || context.node.operationID == "d.music.pitch" {
            return try await retryQuickPublications(context)
        }
        guard definition.outputs.count == 1, definition.outputs[0].id == "output",
              definition.interaction != .textReview else { throw DIssue("此调用没有已登记的单输出保存映射。", code: "workflow.issue.missingSingleOutputMapping") }
        return ["output": .asset(try await publish(context))]
    }
    private var candidateProgress: [UUID: [WorkflowCandidate]] = [:]
    /// In-memory recovery belongs to the original Call, not merely a candidate UUID.
    private struct ImageCallOwner: Equatable {
        let projectID: UUID; let instanceID: UUID
        let node: WorkflowNode; let inputs: [String: WorkflowValue]
        let address: WorkflowExecutionAddress?; let graphID: UUID?
        let prompt: String; let reference: WorkflowAssetReference?
    }
    private var imageCallOwners: [UUID: ImageCallOwner] = [:]
    private var imageCandidateParents: [UUID: UUID] = [:]
    public var hasPendingSaves: Bool { !pending.isEmpty }

    public init(store: ProjectStore, session: WorkbenchSession, registry: WorkflowRegistry = .standard,
                creationText: @escaping @MainActor (String, String) -> String = { _, fallback in fallback },
                defaultIdentity: @escaping @MainActor (WorkflowModelKind) -> String = { _ in "" },
                operationSelection: (@MainActor (String, String?) -> WorkflowModelResolution)? = nil,
                installationBookmark: @escaping @MainActor (String) -> ModelID? = { _ in nil },
                resolveModel: @escaping @MainActor (WorkflowModelKind, String) async throws -> WorkflowModelBinding) {
        self.installationBookmark = installationBookmark
        self.lookup = operationSelection
        self.creationText = creationText
        self.store = store; self.session = session; self.registry = registry; self.resolveModel = resolveModel; self.defaultIdentity = defaultIdentity
    }

    /// Compatibility for existing callers with one model per kind. Exact identity is
    /// still checked in prepare; this never silently substitutes a different model.
    public convenience init(store: ProjectStore, session: WorkbenchSession,
                defaultIdentity: @escaping @MainActor (WorkflowModelKind) -> String = { _ in "" },
                resolveText: @escaping @MainActor () async throws -> WorkflowModelBinding,
                resolveImage: @escaping @MainActor () async throws -> WorkflowModelBinding) {
        self.init(store: store, session: session, defaultIdentity: defaultIdentity) { kind, _ in
            guard kind == .text || kind == .image else { throw DIssue("旧模型解析入口不支持此模态。", code: "workflow.issue.legacyModelMode") }
            let binding = try await (kind == .text ? resolveText() : resolveImage())
            return WorkflowModelBinding(identity: binding.identity, reference: binding.reference,
                backendID: binding.backendID, installationID: binding.installationID, imageRecipe: binding.imageRecipe ?? (kind == .image ? .klein(capability: session.imageCapability) : nil),
                validateLegacyReference: binding.validateLegacyReference, release: binding.release)
        }
    }

    public func resolveLibrarySources(_ sources: [WorkflowLibrarySource]) async throws -> [WorkflowValue] {
        let state = try await store.workflowState()
        let values = try WorkflowAssetContainer.sourceValues(sources, runs: state.archive?.runs ?? [])
        for value in values { for reference in WorkflowAssetContainer.references(in: value) { try await verifyAsset(reference) } }
        return values
    }

    /// A preview borrows one installation at a time, never the execution bindings.
    /// Execution will resolve it again because files may change after confirmation.
    func checkPlannedModel(_ node: WorkflowNode, kind: WorkflowModelKind, hasReference: Bool,
                           original: InferenceRequest? = nil) async throws {
        let identity = node.parameters["modelID"]?.string ?? ""
        try requireSupply(node, identity: identity)
        guard !identity.isEmpty else {
            throw DIssue("Model selection required", code: "state.failure.installedModelRequiredForNode")
        }
        let binding = try await resolveModel(kind, identity)
        let check = Result {
            try Task.checkCancellation()
            guard binding.identity == identity else {
                throw DIssue("Model identity mismatch", code: "workflow.validation.nodeModelUnavailable")
            }
            try validate(binding: binding, node: node)
            if let original, case .image(let image) = original.input {
                let p = node.parameters
                let budget = try WorkflowLanguageMessageForm.memoryBudgetBytes(p)
                guard let recipe = binding.imageRecipe, original.memoryBudgetBytes == budget,
                      original.loadingSelection == (p["loadingStrategy"]?.string == "automatic" ? .automatic : nil),
                      let prompt = p["promptText"]?.string, let seed = p["seed"]?.string.flatMap(UInt64.init),
                      try recipe.request(node: node, prompt: prompt, seed: seed,
                                         references: image.resolvedReferences()) == image else {
                    throw QuickRecipeFailure.incompleteParameters
                }
            }
            try binding.imageRecipe?.preflight(node: node, hasReference: hasReference)
            if let capability = binding.imageRecipe?.capability, WorkflowModelRoutes.isImage(node.operationID) {
                let p = node.parameters
                let envelope = !hasReference && p["projectImageProfile"]?.string == ImageExecutionCapability.verified512.profile.identifier
                    ? ImageExecutionCapability.verified512 : capability
                do {
                    try envelope.validateParameters(width: p["width"]?.integer ?? 512, height: p["height"]?.integer ?? 512,
                        steps: p["steps"]?.integer ?? capability.steps, guidanceScale: Float(p["guidance"]?.decimal ?? 1))
                } catch {
                    if capability != .flux2Dev, p["steps"]?.integer != capability.steps {
                        throw DIssue(error.localizedDescription, code: "workflow.plan.imageSteps",
                                            arguments: ["count": String(capability.steps)])
                    }
                    throw DIssue(error.localizedDescription, code: "workflow.plan.imageParameters")
                }
            }
        }
        await binding.release()
        try check.get()
    }

    public func prepare(_ graph: WorkflowGraph, nodes: [UUID]) async throws -> WorkflowGraph {
        guard bindings.isEmpty else { throw DIssue("上一运行的模型使用权尚未释放。", code: "workflow.issue.previousModelInUse") }
        cancelled = false
        var result = graph
        // Capture defaults before the first suspension; each nonempty node ID remains authoritative.
        let defaults = capturedModelDefaults()
        do {
            for i in result.nodes.indices where nodes.contains(result.nodes[i].id) {
                try checkCancellation()
                let node = result.nodes[i]
                guard let definition = registry.operation(node.operationID)?.definition else {
                    throw DIssue("未知操作，不能准备模型。", nodeID: node.id, code: "workflow.validation.unknownOperationCannotPrepare")
                }
                guard let kind = definition.modelKind else { continue }
                let required = node.parameters["modelID"]?.string ?? ""
                let selected = required.isEmpty ? (WorkflowPlanBinding.identity(for: node.operationID, kind: kind, defaults: defaults) ?? "") : required
                try requireSupply(node, identity: selected)
                let binding = try await resolveModel(kind, selected)
                // Retain immediately: validation/cancellation after await must release it too.
                bindings[node.id] = binding
                try requireSupply(node, identity: binding.identity)
                guard !binding.identity.isEmpty, selected.isEmpty || selected == binding.identity else {
                    throw DIssue("节点模型缺失或身份不符，不会改用当前模型。", nodeID: node.id, code: "workflow.validation.nodeModelUnavailable")
                }
                if let route = DeclaredModel.route(node.operationID) { try route.check(binding) }
                else if kind == .image && binding.imageRecipe == nil { throw DIssue("图像实现未提供执行配方。", nodeID: node.id, code: "workflow.validation.imageExecutionRecipeMissing") }
                result.nodes[i].parameters["modelID"] = .text(binding.identity)
                try checkCancellation()
            }
            return result
        } catch { await finish(); throw error }
    }
    public func finish() async {
        let captured = bindings; bindings = [:]
        if !captured.isEmpty, activity.current?.finished == false {
            activity.update(phase: "releasing")
            reportProgress(.init("phase.releasing"))
        }
        for binding in captured.values { await binding.release() }
    }
    public func cancel() async {
        cancelled = true
        if let pressureRetryToken { session.lowMemoryDecisions?.cancelPressureRetry(entryToken: pressureRetryToken) }
        // A stop during lease teardown suppresses remaining attempts. The
        // binding is already draining, so keep its actual stage visible.
        if activity.current?.stage != "releasing" { activity.update(phase: "cancelling") }
        activeOperation?.cancel()
        if let textSession { await textSession.cancel() }
        if let activeRun { await activeRun.cancel(); _ = await activeRun.outcome() }
    }
    private func checkCancellation() throws { if cancelled || Task.isCancelled { throw CancellationError() } }


    /// Freeze selected identities without resolving files or acquiring leases in unselected branches.
    public func freezeModels(in graph: WorkflowGraph, using supplied: [String: String]? = nil) -> WorkflowGraph {
        let defaults = supplied ?? capturedModelDefaults()
        var value = graph
        for i in value.nodes.indices {
            if let kind = registry.operation(value.nodes[i].operationID)?.definition.modelKind,
               value.nodes[i].parameters["modelID"] == .text("") {
                value.nodes[i].parameters["modelID"] = .text(WorkflowPlanBinding.identity(for: value.nodes[i].operationID, kind: kind, defaults: defaults) ?? "")
            }
            switch value.nodes[i].control {
            case .branch(let rule, let yes, let no): value.nodes[i].control = .branch(predicate: rule, then: freezeModels(in: yes, using: defaults), otherwise: freezeModels(in: no, using: defaults))
            case .map(let body, let keep): value.nodes[i].control = .map(body: freezeModels(in: body, using: defaults), continueOnFailure: keep)
            case .loop(let body, let schema, let maximum, let rule): value.nodes[i].control = .loop(body: freezeModels(in: body, using: defaults), stateSchema: schema, maximumIterations: maximum, until: rule)
            default: break
            }
        }
        return value
    }
    public func selection(for node: WorkflowNode) -> WorkflowModelResolution? {
        lookup?(node.operationID, node.parameters["modelID"]?.string)
    }
    public func capturedModelDefaults() -> [String: String] {
        guard let lookup else {
            return Dictionary(uniqueKeysWithValues: WorkflowModelKind.allCases.map { ($0.rawValue, defaultIdentity($0)) })
        }
        var result = [String: String]()
        for definition in registry.definitions where definition.modelKind != nil {
            let selection = lookup(definition.id, nil)
            if selection.isAutomatic, let id = selection.identity { result["op:" + definition.id] = id }
        }
        return result
    }
    func capturedInstallation(for node: WorkflowNode) -> ModelID? {
        let choice = selection(for: node)
        guard let identity = node.parameters["modelID"]?.string ?? choice?.identity else { return nil }
        if let saved = installationBookmark(identity) { return saved }
        return choice?.identity == identity ? choice?.installation : nil
    }
    func captureBindings(_ checkpoint: inout WorkflowPlanCheckpoint) {
        var ids = [String: UUID]()
        func visit(_ plan: WorkflowPlan) {
            for step in plan.steps {
                if let model = step.node.parameters["modelID"]?.string ?? selection(for: step.node)?.identity,
                   let id = capturedInstallation(for: step.node) {
                    ids[model] = id.rawValue
                }
                switch step.kind {
                case .call:
                    if step.effect == .externalExport { checkpoint.exportDirectoryIdentity = destinationIdentity }
                case .branch(_, let yes, let no): visit(yes); visit(no)
                case .invoke(_, let body), .map(let body, _), .loop(let body, _, _, _): visit(body)
                }
            }
        }
        visit(checkpoint.plan)
        if !ids.isEmpty { checkpoint.installationIDs = ids }
    }
    func clearPlanBindings() {
        capturedInstallations = nil
        legacyReferences.removeAll()
        capturedDestination = nil
        requiresCapturedDestination = false
        confirmedExportStep = nil
    }
    private func planBinding(_ kind: WorkflowModelKind, _ identity: String) async throws -> WorkflowModelBinding {
        let binding = try await resolveModel(kind, identity)
        guard let capturedInstallations else { return binding }
        do {
            if let expected = capturedInstallations[identity] {
                guard binding.installationID?.rawValue == expected else {
                    throw DIssue("Selected installation changed.", code: "workflow.issue.modelIdentityMismatch")
                }
            } else {
                let originals = legacyReferences[identity] ?? []
                for old in originals {
                    guard old.directory.isFileURL, old.revision == binding.reference.revision,
                          old.directory.standardizedFileURL.path == binding.reference.directory.standardizedFileURL.path,
                          old.installationID == nil || old.installationID == binding.reference.installationID else {
                        throw DIssue("Selected installation changed.", code: "workflow.issue.modelIdentityMismatch")
                    }
                }
                if originals.isEmpty || originals.contains(where: { $0.installationID == nil }) {
                    try await binding.validateLegacyReference(originals.isEmpty)
                }
            }
            return binding
        } catch {
            await binding.release()
            throw error
        }
    }
    func beginQuickPlan(node: WorkflowNode, installationID: UUID?, originals: [ModelReference]) throws {
        try beginPlan()
        if let installationID {
            guard let identity = node.parameters["modelID"]?.string, !identity.isEmpty else {
                throw DIssue("Selected installation changed.", code: "workflow.issue.modelIdentityMismatch")
            }
            capturedInstallations = [identity: installationID]
        } else {
            capturedInstallations = [:]
            if let identity = node.parameters["modelID"]?.string { legacyReferences[identity] = originals }
        }
    }
    public func beginPlan(checkpoint: WorkflowPlanCheckpoint? = nil, confirmedExportStep: UUID? = nil) throws {
        guard bindings.isEmpty, activeRun == nil, !languageCallActive else { throw DIssue("上一操作尚未释放。", code: "workflow.issue.previousOperationActive") }
        capturedInstallations = checkpoint.map { $0.installationIDs ?? [:] }
        legacyReferences = checkpoint?.legacyModelReferences ?? [:]
        for record in checkpoint?.records ?? [] {
            guard let identity = record.step.node.parameters["modelID"]?.string,
                  capturedInstallations?[identity] == nil else { continue }
            for execution in record.step.executionRecords ?? [] {
                legacyReferences[identity, default: []].append(execution.model)
            }
        }
        capturedDestination = checkpoint?.exportDirectoryIdentity
        requiresCapturedDestination = checkpoint != nil
        self.confirmedExportStep = confirmedExportStep
        admissionStarted = true; cancelled = false; languagePreview = ""
    }
    /// Plan Call is the only lazy admission point. A branch/tool does not own a model by itself.
    public func executeCall(_ context: WorkflowExecutionContext) async throws -> WorkflowOperationResult {
        admissionStarted = true
        if backgroundLanguageAdmission && !WorkflowModelRoutes.acceptsOrderedMessages(context.node.operationID) {
            throw DIssue("Background language services accept only the declared text operations.", code: "workflow.validation.backgroundTextOperationRequired")
        }
        try checkCancellation()
        guard !languageCallActive, bindings.isEmpty, let operation = registry.operation(context.node.operationID) else { throw DIssue("操作未注册或上一模型租约未释放。", code: "workflow.issue.operationOrModelActive") }
        try registry.validate(context.node)
        try registry.validateInputs(context.inputs, node: context.node, connectedPorts: Set(context.inputs.keys))
        if pending[context.stepID] != nil { try checkRewriteOwner(context) }
        languageCallActive = true
        if recordedExecutionStep != context.stepID {
            recordedExecutionStep = context.stepID; recordedExecutions.removeAll(keepingCapacity: false)
        }
        activity.begin(context)
        let activityTask = activityBridge()
        defer { activityTask.cancel() }
        publicationContexts[context.stepID] = context
        defer {
            languageCallActive = false; activeOperation = nil
            if !hasPendingPublication(stepID: context.stepID) { publicationContexts.removeValue(forKey: context.stepID) }
        }
        do {
            // Execution admission checks exact captured inputs, including direct
            // assets that do not pass through an asset-reference node.
            let textInputs = Set(context.inputs.values.flatMap { $0.datum?.assetReferences ?? [] }.filter { $0.kind == .text })
            for reference in textInputs { try await verifyAsset(reference) }
            // Image publications use candidate attempt IDs. Their service restores all
            // retained bytes before lazily acquiring a model for any missing candidate.
            if !operation.definition.usesImageCandidates, pending[context.stepID] == nil, let kind = operation.definition.modelKind {
                let identity = context.node.parameters["modelID"]?.string ?? ""
                guard !identity.isEmpty else { throw DIssue("请为节点选择模型。", nodeID: context.node.id, code: "workflow.validation.nodeModelSelectionRequired") }
                try requireSupply(context.node, identity: identity)
                let binding = try await planBinding(kind, identity)
                bindings[context.node.id] = binding
                guard binding.identity == identity else { throw DIssue("指定模型身份不一致；不会替换。", code: "workflow.issue.modelIdentityMismatch") }
                try checkCancellation()
            }
            let child = Task { @MainActor in try await operation.execute(context, self) }
            activeOperation = child
            let result = try await withTaskCancellationHandler { try await child.value } onCancel: { child.cancel() }
            await finish()
            switch result {
            case .outputs: activity.end(phase: "completed")
            case .reviewText, .choose, .reviewValue, .humanTask: activity.end(phase: "waiting")
            }
            // A published result survives cancellation during lease release. The interpreter
            // persists it before honoring stop, so a later resume cannot generate it twice.
            return result
        } catch {
            await finish()
            let stopped = error is CancellationError || (error as? WorkflowOutputValidationFailure)?.stopped == true
            activity.end(phase: stopped ? "cancelled" : "failed")
            throw error
        }
    }
    func performDeclared(_ route: DeclaredModel, _ context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        let binding = try model(for: context)
        let owner = session.artifactStore ?? store
        let root = owner.artifactDirectory.appendingPathComponent(
            (context.stepID.uuidString + "-" + UUID().uuidString).lowercased(), isDirectory: true)
        let request = try await route.request(context, binding: binding, host: self, directory: root)
        guard case .declared(let call) = request.input else { throw InferenceFailure.invalidRequest("Missing invocation") }
        let prompt = call.prompt
        if route.task == .text {
            return try await generateLanguage(request: request, binding: binding, context: context, preserved: [], taskName: prompt)
        }
        let (result, _) = try await infer(request, binding: binding)
        let (file, data, metadata) = try await owner.readDeclaredOutput(result, request: request, route: route)
        let details = result.metadata.merging(["backend": binding.backendID, "modelIdentity": binding.identity]) { _, new in new }
        pending[context.stepID] = Publication(id: UUID(), data: data, mediaType: file.mediaType, metadata: metadata,
            parents: context.inputs.values.flatMap { $0.datum?.assetReferences ?? [] }, request: request, details: details, taskName: prompt)
        return try await publish(context)
    }

    public func transformAudio(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        let (url, asset) = try await store.workflowMedia(reference)
        guard let audio = asset.metadata.audio else { throw DIssue("缺少原声音频规格。", code: "workflow.issue.missingSourceAudioFormat") }
        let p = context.node.parameters
        let range = p["whole"]?.flag == false ? AudioFrameRange(startFrame: Int64(p["startFrame"]?.integer ?? -1), endFrame: Int64(p["endFrame"]?.integer ?? -1)) : nil
        let rate = p["sampleRate"]?.integer ?? 0, channels = p["channels"]?.integer ?? 0
        let data = try await WorkflowCPU.run {
            try WorkflowAudioPrograms.transform(at: url, registered: audio, range: range,
                sampleRate: rate == 0 ? nil : rate, channels: channels == 0 ? nil : channels)
        }
        try checkCancellation()
        return try await publishMedia(data, mediaType: "audio/wav", parents: [reference], context: context)
    }
    public func readData(_ reference: WorkflowAssetReference) async throws -> Data { try await store.workflowData(reference) }
    public func publishMedia(_ data: Data, mediaType: String, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] == nil {
            pending[context.stepID] = Publication(id: UUID(), data: data, mediaType: mediaType, metadata: .init(),
                parents: parents, request: nil, details: [:])
        }
        return try await publish(context)
    }
    private func model(for context: WorkflowExecutionContext) throws -> WorkflowModelBinding {
        guard let binding = bindings[context.node.id], binding.identity == context.node.parameters["modelID"]?.string else {
            throw DIssue("模型未绑定到本次操作。", code: "workflow.issue.modelOperationBinding")
        }
        try validate(binding: binding, node: context.node)
        return binding
    }
    private func requireSupply(_ node: WorkflowNode, identity: String) throws {
        guard WorkflowModelRoutes.offersOperation(node.operationID),
              WorkbenchModelAvailability.offers(configurationIdentity: identity) else {
            throw DIssue("This model is unavailable.", code: "model.availability.notInThisVersion")
        }
    }
    private func validate(binding: WorkflowModelBinding, node: WorkflowNode) throws {
        if let pin = node.recipeInstallation {
            guard pin.identity == binding.identity, pin.selected == binding.installationID?.rawValue,
                  pin.executable == binding.reference.installationID, pin.revision == binding.reference.revision else {
                throw DIssue("Selected installation changed.", code: "workflow.issue.modelIdentityMismatch")
            }
        }
        try requireSupply(node, identity: binding.identity)
        if let route = DeclaredModel.route(node.operationID) { return try route.check(binding) }
        if let module = CompiledTextRegistration.identity(binding.identity) {
            guard module.offered, binding.reference.revision == module.revision,
                  binding.backendID == module.backendID, binding.textCapability == module.capability,
                  binding.operationID == module.operation,
                  node.operationID == module.operation || (module.rewrite && node.operationID == "d.text.rewrite") else {
                throw DIssue("Incompatible model", code: "workflow.issue.modelCapabilityMismatch")
            }
            return
        }
        if CompiledTextRegistration.operation(node.operationID) != nil || binding.textCapability?.module != nil {
            throw DIssue("Unregistered model", code: "workflow.issue.modelCapabilityMismatch")
        }
        if node.operationID == "d.text.rewrite" || node.operationID == "d.model.language" {
            let spec = binding.identity.hasPrefix("text:")
                ? TextModelProfiles.byRevision[String(binding.identity.dropFirst(5))] : nil
            if spec?.factory == .qwenVLM ||
                binding.textCapability?.profile == TextExecutionCapability.qwen35VLMProfile ||
                binding.operationID.map(WorkflowModelRoutes.acceptsOrderedMessages) == true {
                guard let spec, spec.factory == .qwenVLM, spec.offered,
                      binding.reference.revision == spec.profile.revision,
                      binding.operationID == spec.profile.operationID,
                      binding.textCapability?.profile == TextExecutionCapability.qwen35VLMProfile,
                      WorkflowModelRoutes.additionalOperations(identity: binding.identity).contains(node.operationID) else {
                    throw DIssue("Incompatible model", code: "workflow.issue.modelCapabilityMismatch")
                }
                return
            }
        }
        if [WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38, WorkflowModelRoutes.fluxDev, WorkflowModelRoutes.ace].contains(node.operationID), binding.operationID == nil {
            throw DIssue("所选模型未提供此能力契约。", code: "workflow.issue.missingModelCapability")
        }
        if let operationID = binding.operationID, operationID != node.operationID {
            throw DIssue("模型身份与此节点的能力契约不匹配；不会静默改用其他实现。", code: "workflow.issue.modelCapabilityMismatch")
        }
    }
    private func infer(_ request: InferenceRequest, binding: WorkflowModelBinding, pressureRetry: InferencePressureRetry? = nil, terminal: ((InferenceResult?, String, RunOutcome, (any Error)?, InferenceRun) -> Void)? = nil) async throws -> (InferenceResult, String) {
        try request.validate(); try checkCancellation()
        let run: InferenceRun
        if let pressureRetry { run = try await pressureRetry.start() }
        else { run = try await session.engine.submit(request, backendID: binding.backendID) }
        activeRun = run
        activity.beginRequest(request.id, cancelling: cancelled)
        if !cancelled, request.input.capability != .textGeneration || pressureRetry != nil {
            reportProgress(.init("phase.preparing"))
        }
        if cancelled || Task.isCancelled { await run.cancel() }
        let limit = binding.textCapability?.profile == TextExecutionCapability.qwen35VLMProfile
            ? WorkflowTextResponseFile.maximumBytes : 1_048_576
        let collector = WorkflowEventCollector(maximumBytes: limit)
        // The actor consumes each delta independently of MainActor scheduling.
        // Video transitions can be shorter than a text refresh. Forward these
        // sparse events in order and never replay them from a stale snapshot.
        let consumer = Task { [weak self] in
            if request.input.capability == .videoGeneration {
                return await collector.consume(run) { [weak self] message in
                    self?.reportGeneration(message, requestID: request.id)
                }
            }
            return await collector.consume(run)
        }
        var displayedRevision = -1, displayPublications = 0
        var displayedProgress: WorkflowProgressMessage?
        var displayedThought = 0
        let showThought: Bool = if case .text(let input) = request.input {
            input.thinking?.enableThinking != false && binding.textCapability?.profile == TextExecutionCapability.qwen35VLMProfile
        } else { false }
        let collectionStarted = ContinuousClock.now
        let display = Task { @MainActor [weak self] in
            var reasoning = false, hasThought = false
            while !Task.isCancelled {
                let snapshot = await collector.snapshot()
                guard !Task.isCancelled, self?.activity.current?.requestID == request.id else { return }
                if showThought, displayedThought != snapshot.reasoningRevision {
                    displayedThought = snapshot.reasoningRevision
                    if let value = snapshot.thoughtPreview {
                        hasThought = true
                        self?.languageThoughtPreviewChanged(request.id, value)
                    }
                }
                let thinking = hasThought && !WorkflowEventCollector.hasVisibleText(snapshot.text)
                if thinking != reasoning {
                    reasoning = thinking
                    self?.activity.observeReasoning(thinking, requestID: request.id)
                    self?.languageReasoningChanged(request.id, thinking)
                }
                if let message = snapshot.progress, message != displayedProgress {
                    displayedProgress = message
                    if request.input.capability == .textGeneration, let steps = message.steps {
                        self?.reportProgress(steps)
                    } else {
                        self?.reportGeneration(message, requestID: request.id)
                    }
                }
                if snapshot.revision != displayedRevision, let self {
                    displayedRevision = snapshot.revision
                    displayPublications += 1
                    self.languagePreview = snapshot.text
                    self.languagePreviewChanged(request.id, snapshot.text)
                }
                do { try await Task.sleep(for: .milliseconds(80)) } catch { break }
            }
        }
        let failure = await withTaskCancellationHandler {
            await consumer.value
        } onCancel: {
            // Keep draining accepted events until Runtime finishes after release.
            // Cancelling this reader would discard its already queued prefix.
            Task { await run.cancel() }
        }
        display.cancel()
        await display.value
        // Flush the last prefix even for failure/cancellation, before caller persistence.
        let final = await collector.snapshot()
        let text = final.text
        if showThought, final.reasoningRevision != displayedThought, let value = final.thoughtPreview {
            languageThoughtPreviewChanged(request.id, value)
        }
        languagePreview = text
        activity.observeReasoning(false, requestID: request.id)
        languageReasoningChanged(request.id, false)
        languagePreviewChanged(request.id, text)
        let outcome = await run.outcome()
        // Flush sampled audio/image progress only on successful completion.
        if case .completed = outcome, failure == nil, request.input.capability != .textGeneration,
           let message = final.progress, message != displayedProgress {
            reportGeneration(message, requestID: request.id)
        }
        activeRun = nil
        await retainExecutionRecord(run)
        let original: InferenceResult? = if case .completed(let value) = outcome { value } else { nil }
        let duration = collectionStarted.duration(to: .now).components
        let metrics = ["application.stream.deltas": String(final.deltaCount),
            "application.stream.bytes": String(final.byteCount),
            "application.stream.displayPublications": String(displayPublications + 1),
            "application.stream.seconds": String(Double(duration.seconds) + Double(duration.attoseconds) / 1e18)]
        let measured = InferenceResult(artifacts: original?.artifacts ?? [],
            metadata: (original?.metadata ?? [:]).merging(metrics) { _, measured in measured }, textResponse: original?.textResponse ?? final.partialResponse)
        terminal?(measured, text, outcome, failure, run)
        if case .failed(let authoritativeFailure) = outcome {
            switch authoritativeFailure {
            case .inputIntegrityChanged, .resourceCleanupUnconfirmed, .memoryPressureStopped: throw authoritativeFailure
            default: break
            }
        }
        try checkCancellation()
        if let failure { throw failure }
        switch outcome {
        case .completed: return (measured, text)
        case .cancelled: throw CancellationError()
        case .failed(let error): throw error
        }
    }
    public func generateLanguage(task: String, content: String?, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        let binding = try model(for: context)
        if let route = DeclaredModel.route(context.node.operationID) {
            guard route.task == .text, content == nil, task.isEmpty || context.node.parameters["task"] == .text(task)
            else { throw InferenceFailure.invalidRequest("Mismatched language inputs") }
            return try await performDeclared(route, context)
        }
        reportProgress(.init("preparingContext"))
        // Never derive a title from ordered chat history, attachment text or reasoning.
        let prompt = (context.node.parameters["messagesJSON"]?.string ?? "").isEmpty ? task : (context.graphID == nil ? nil : "")
        return try await withLanguageRequest(task: task, content: content, context: context, binding: binding) { request in
            try await generateLanguage(request: request, binding: binding, context: context, preserved: [], taskName: prompt)
        }
    }
    /// Shared by Quick, workflow and chat. A retry retains the exact frozen
    /// request, including seed/context/files, and changes residency only.
    private func generateLanguage(request: InferenceRequest, binding: WorkflowModelBinding,
                                  context: WorkflowExecutionContext,
                                  preserved: [WorkflowAssetReference], rewriteParents: [WorkflowAssetReference]? = nil,
                                  pressureRetry: InferencePressureRetry? = nil, taskName: String? = nil) async throws -> WorkflowAssetReference {
        languagePreview = ""; lastLanguageContent = nil
        languagePreviewChanged(context.stepID, "")
        var terminalContent: WorkflowLanguageContent?
        var terminalMetadata: [String: String] = [:]
        var failure: (any Error)?
        var stoppedRun: InferenceRun?
        do {
            _ = try await infer(request, binding: binding, pressureRetry: pressureRetry) { result, prefix, outcome, collectorError, run in
                stoppedRun = run
                let raw = result?.textResponse?.rawText ?? prefix
                let end: WorkflowLanguageEnd
                switch outcome {
                case .cancelled: end = .init(collectorError == nil || collectorError is CancellationError ? .stopped : .executionError, diagnostic: collectorError?.localizedDescription)
                case .failed(let error):
                    let cause: WorkflowLanguageEnd.Cause
                    switch error { case .inputIntegrityChanged: cause = .inputIntegrity; case .resourceCleanupUnconfirmed: cause = .cleanupUnconfirmed; case .memoryPressureStopped: cause = .pressureStopped; default: cause = .executionError }
                    end = .init(cause, diagnostic: error.localizedDescription)
                case .completed:
                    if let collectorError { end = .init(.executionError, diagnostic: collectorError.localizedDescription) }
                    else if result?.metadata["stopReason"] == "length" || result?.textResponse?.finishReason == .length { end = .init(.length) }
                    else if result?.textResponse?.finishReason == .incomplete || result?.metadata["stopReason"] == "unknown" { end = .init(.unknown) }
                    else { end = .init(.completed) }
                }
                terminalMetadata = result?.metadata ?? [:]
                terminalContent = .init(rawText: raw, response: result?.textResponse, end: end)
            }
        } catch { failure = error }
        var replacement: String?
        if rewriteParents != nil, let captured = terminalContent, captured.end?.cause == .completed {
            if failure == nil, let response = captured.response,
               response.finishReason == .stop, response.toolCalls.isEmpty,
               let text = response.finalText,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               text.utf8.count <= 1_048_576 {
                replacement = text
            } else {
                let cause: WorkflowLanguageEnd.Cause = failure is CancellationError
                    ? .stopped : (failure == nil ? .invalidOutput : .executionError)
                terminalContent = .init(rawText: captured.rawText, response: captured.response,
                                        end: .init(cause, diagnostic: failure?.localizedDescription))
            }
        }
        var published: WorkflowAssetReference?
        if let terminalContent, !terminalContent.rawText.isEmpty {
            // The exact caller takes over display before persistence or transient clearing.
            lastLanguageContent = (context.stepID, terminalContent)
            languageContentChanged(context.stepID, terminalContent)
            let details = terminalMetadata.merging(["backend": binding.backendID, "modelIdentity": binding.identity,
                "outputValidation": "raw model response retained; final-only parsing is separate"]) { _, new in new }
            let parents = (rewriteParents ?? context.inputs.values.flatMap { $0.datum?.assetReferences ?? [] }) + preserved
            if let replacement {
                var verified = details
                verified["outputValidation"] = "validated final text"
                pending[context.stepID] = Publication(id: UUID(), data: Data(replacement.utf8),
                    mediaType: "text/plain", metadata: .init(), parents: parents,
                    request: request, details: verified)
            } else {
                pending[context.stepID] = Publication(id: UUID(), data: Data(),
                    mediaType: WorkflowTextResponseFile.mediaType, metadata: .init(),
                    parents: parents, request: request, details: details, languageContent: terminalContent, taskName: taskName)
            }
            do { published = try await publish(context, retainingPartial: rewriteParents != nil) }
            catch var error as WorkflowSaveFailure { error.languageEnd = terminalContent.end; throw error }
        }
        // This point is after runtime release AND successful partial publication.
        // A failed save never opens a retry or repeats inference on save recovery.
        if failure as? InferenceFailure == .memoryPressureStopped,
           request.explicitLowMemoryMethod == nil,
           let owner = session.lowMemoryDecisions,
           let stoppedRun, let sealedRetry = await stoppedRun.pressureRetry(),
           let record = recordedExecutions.last, record.reason == "pressureStopped",
           !cancelled, !Task.isCancelled {
            try sealedRetry.plan.validateSemantics(original: request)
            let project = await store.snapshot()
            try checkCancellation()
            let proposal = LowMemoryDecisionStore.PressureRetry(request: request, record: record)
            pressureRetryToken = record.submissionID
            defer { pressureRetryToken = nil }
            let retry = try await owner.decidePressureRetry(proposal)
            try checkCancellation()
            if retry {
                let currentProject = await store.snapshot()
                let sameLocation = try await store.matchesLocation(store.rootURL)
                try checkCancellation()
                guard pressureRetryToken == record.submissionID,
                      recordedExecutions.last?.submissionID == record.submissionID,
                      currentProject.id == project.id,
                      currentProject.effectiveInstanceID == project.effectiveInstanceID, sameLocation,
                      let captured = bindings[context.node.id], captured.identity == binding.identity,
                      captured.reference == binding.reference, captured.backendID == binding.backendID,
                      let original = publicationContexts[context.stepID], original.node == context.node,
                      original.inputs == context.inputs, original.address == context.address,
                      original.graphID == context.graphID else { throw CancellationError() }
                languageRetryStarted(context.stepID)
                return try await generateLanguage(request: sealedRetry.plan.request, binding: binding, context: context,
                    preserved: preserved + (published.map { [$0] } ?? []),
                    rewriteParents: rewriteParents, pressureRetry: sealedRetry, taskName: taskName)
            }
        }
        if let published {
            if rewriteParents != nil, replacement == nil {
                throw rewriteFailure(published, end: terminalContent?.end)
            }
            return published
        }
        if let failure { throw failure }
        throw DIssue("未生成内容。", code: "partial.empty")
    }
    private func withLanguageRequest<Result>(task: String, content: String?, context: WorkflowExecutionContext,
                                             binding: WorkflowModelBinding,
                                             perform: @MainActor (InferenceRequest) async throws -> Result) async throws -> Result {
        admissionStarted = true
        var p = context.node.parameters
        if context.node.operationID == "d.text.rewrite" {
            if binding.textCapability?.module == nil { p["thinking"] = .text("off") }
            if p["maximumOutputTokens"] == nil { p["maximumOutputTokens"] = .integer(128) }
        }
        let messagesJSON = p["messagesJSON"]?.string ?? ""
        guard !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !messagesJSON.isEmpty else { throw DIssue("任务或有序消息不能为空。", code: "workflow.issue.emptyLanguageRequest") }
        let prompt = task + (content.map { "\n\nContent:\n" + $0 } ?? "")
        let capability = binding.textCapability ?? session.textCapability
        let visual = capability?.profile == TextExecutionCapability.qwen35VLMProfile
        // The scope includes partial preparation, validation, preview and the
        // entire run (including drain and any retry of the frozen request).
        var prepared: [PreparedVisualInput] = []
        defer { for image in prepared { image.removeIfOwned() } }
        if let value = context.inputs["images"] {
            guard visual else { throw DIssue("此文字实现不支持图像。", code: "workflow.issue.imageInputUnsupported") }
            let references = try WorkflowPortDefinition("images", "", kinds: [.image, .list], required: false, assetListKind: .image).resolveAssets(value)
            for reference in references {
                try checkCancellation()
                let asset = try await store.assetMetadataSnapshot(id: reference.assetID, reference: reference).asset
                let bytes = try await store.workflowData(reference)
                // HEIC needs only the pinned bytes, never a second store snapshot.
                let url = asset.mediaType == "image/heic" ? nil : try await store.assetURL(for: asset)
                try checkCancellation()
                let image = try await PreparedVisualInput.make(bytes, mediaType: asset.mediaType,
                    metadata: asset.metadata, url: url, sourceSHA256: reference.sha256)
                prepared.append(image)
                try checkCancellation()
            }
        }
        let images = prepared.map(\.reference)
        var videos: [TextVideoReference] = []
        if let value = context.inputs["video"] {
            guard visual else { throw DIssue("此文字实现不支持视频。", code: "workflow.issue.videoInputUnsupported") }
            let references = try WorkflowPortDefinition("video", "", kinds: [.video, .list], required: false, assetListKind: .video).resolveAssets(value)
            for reference in references {
                let (url, asset) = try await store.workflowMedia(reference)
                guard asset.mediaType == "video/mp4", let metadata = asset.metadata.video else { throw DIssue("视频理解需要完整的 MP4 和真实时长。", code: "workflow.issue.videoInputFormat") }
                let bytes = try await store.workflowData(reference)
                videos.append(.init(url: url, byteCount: UInt64(bytes.count), contentSHA256: reference.sha256,
                    durationSeconds: Double(metadata.durationNumerator) / Double(metadata.durationDenominator)))
            }
        }
        var messages = try WorkflowLanguageMessageForm.messages(messagesJSON, images: images, videos: videos)
        if messages != nil {
            guard task.isEmpty, content == nil || content == "" else { throw DIssue("有序消息模式请清空任务和内容；不会猜测消息插入位置。", code: "workflow.issue.orderedMessageConflict") }
        } else if videos.count > 1 {
            messages = [.init(role: .user, parts: images.map(TextMessagePart.image) + videos.map(TextMessagePart.video) + [.text(prompt)])]
        }
        let processing: TextVisualProcessing? = visual && (!images.isEmpty || !videos.isEmpty) ? .init(
            minimumPixels: (p["minimumPixels"]?.integer ?? 0) == 0 ? nil : p["minimumPixels"]?.integer,
            maximumPixels: (p["maximumPixels"]?.integer ?? 0) == 0 ? nil : p["maximumPixels"]?.integer,
            maximumVideoFrames: p["maximumVideoFrames"]?.integer ?? 64) : nil
        let input = TextRequest(prompt: messages == nil ? prompt : "", maxTokens: p["maximumOutputTokens"]?.integer ?? 256,
            temperature: Float(p["temperature"]?.decimal ?? 0.7), topP: Float(p["topP"]?.decimal ?? 0.95),
            execution: .init(profile: capability?.profile ?? TextExecutionCapability.qwen2Profile, maximumPromptTokens: p["maximumPromptTokens"]?.integer ?? 2048),
            images: messages == nil && !images.isEmpty ? images : nil, video: messages == nil ? videos.first : nil, visualProcessing: processing,
            messages: messages, tools: try WorkflowLanguageMessageForm.tools(p["toolsJSON"]?.string ?? ""),
            thinking: try WorkflowLanguageMessageForm.thinking(p), seed: try WorkflowLanguageMessageForm.seed(p),
            loadingStrategy: try WorkflowLanguageMessageForm.loadingStrategy(p),
            chatTemplateOverride: (p["chatTemplateOverride"]?.string ?? "").isEmpty ? nil : p["chatTemplateOverride"]?.string,
            topK: p["topK"]?.integer, minP: p["minP"]?.decimal.map(Float.init),
            presencePenalty: p["presencePenalty"]?.decimal.map(Float.init),
            repetitionPenalty: p["repetitionPenalty"]?.decimal.map(Float.init))
        try capability?.validate(input)
        let request = InferenceRequest(id: context.stepID, model: binding.reference, input: .text(input),
            memoryBudgetBytes: try WorkflowLanguageMessageForm.memoryBudgetBytes(p),
            priority: backgroundLanguageAdmission ? .background : nil,
            loadingSelection: p["loadingStrategy"] == .text("automatic") ? .automatic : nil)
        return try await perform(request)
    }
    /// Uses the same request construction and model lease without entering inference.
    public func previewLanguageTemplate(node: WorkflowNode, inputs: [String: WorkflowValue]) async throws -> TextTemplatePreview {
        guard !languageCallActive, bindings.isEmpty, let preview = session.previewTextTemplate else {
            throw DIssue("模板预览当前不可用或已有操作尚未释放。", code: "workflow.issue.templatePreviewBusy")
        }
        try registry.validate(node)
        guard WorkflowModelRoutes.acceptsOrderedMessages(node.operationID),
              CompiledTextRegistration.operation(node.operationID) == nil,
              let identity = node.parameters["modelID"]?.string, !identity.isEmpty else {
            throw DIssue("请选择支持模板预览的明确文字模型。", code: "workflow.issue.templateModelRequired")
        }
        languageCallActive = true
        defer { languageCallActive = false }
        try requireSupply(node, identity: identity)
        let binding = try await resolveModel(.text, identity)
        do {
            guard binding.identity == identity else { throw DIssue("模板模型身份不一致。", code: "workflow.issue.templateIdentityMismatch") }
            try validate(binding: binding, node: node)
            try Task.checkCancellation()
            let context = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: inputs)
            let result = try await withLanguageRequest(task: node.parameters["task"]?.string ?? "", content: nil,
                                                       context: context, binding: binding) { request in
                guard case .text(let text) = request.input else { throw DIssue("模板请求类型无效。", code: "workflow.issue.templateRequestType") }
                return try await preview(binding.reference, text)
            }
            await binding.release()
            return result
        } catch { await binding.release(); throw error }
    }
    public func readLanguageEnd(_ reference: WorkflowAssetReference) async throws -> WorkflowLanguageEnd? {
        try await store.workflowLanguageContent(reference).end
    }
    public func readLanguageResponse(_ reference: WorkflowAssetReference) async throws -> TextResponse? {
        if let response = try await store.workflowTextResponse(reference) { return response }
        _ = try await store.workflowData(reference)
        guard let record = try await store.workflowState().archive?.assets.first(where: { $0.reference == reference }),
              let encoded = record.metadata["textResponse.v1"] else { return nil }
        guard encoded.utf8.count <= 4 * 1_048_576 else { throw DIssue("模型响应记录超过解析预算。", code: "workflow.issue.responseParsingBudget") }
        return try JSONDecoder().decode(TextResponse.self, from: Data(encoded.utf8))
    }
    public func generateMusic(_ input: AudioRequest, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        let binding = try model(for: context)
        guard input.noteSequence != nil, let capability = session.musicCapability else { throw DIssue("需要 MRT2 的真实音符条件配方。", code: "workflow.issue.mrt2RecipeRequired") }
        try input.validate(); try capability.validateDuration(input.durationSeconds)
        return try await generateMedia(.audio(input), mediaType: "audio/wav", parents: parents, binding: binding, context: context)
    }
    public func generateACE(context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        let binding = try model(for: context)
        guard binding.operationID == WorkflowModelRoutes.ace else { throw DIssue("ACE实现未绑定。", code: "workflow.issue.aceNotBound") }
        let p = context.node.parameters
        let prompt = try await WorkflowLanguageOperations.text(context.inputs["prompt"], fallback: p["promptText"]?.string ?? "", services: self)
        let lyrics = try await WorkflowLanguageOperations.text(context.inputs["lyrics"], fallback: p["lyricsText"]?.string ?? "", services: self)
        func source(_ port: String) async throws -> AudioSourceReference? {
            guard let value = context.inputs[port] else { return nil }
            let reference = try WorkflowExecution.asset(value, kind: .audio, port: port, node: context.node)
            let (url, asset) = try await store.workflowMedia(reference)
            guard let format = asset.metadata.audio?.format, let sampleRate = Int(exactly: format.sampleRate) else { throw DIssue("缺少可核验的音频规格。", code: "workflow.issue.missingAudioSpecification") }
            return AudioSourceReference(url: url, sha256: reference.sha256, frameCount: format.frameCount,
                sampleRate: sampleRate, channels: format.channelCount)
        }
        let reference = try await source("reference"), original = try await source("source")
        let input = try WorkflowACEOperation.request(node: context.node, prompt: prompt, lyrics: lyrics, reference: reference, source: original)
        return try await generateMedia(.audio(input), mediaType: "audio/wav",
            parents: context.inputs.values.flatMap { $0.datum?.assetReferences ?? [] }, binding: binding, context: context)
    }
    public func generateVideo(context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        let binding = try model(for: context), p = context.node.parameters
        guard let seed = UInt64(p["seed"]?.string ?? "") else { throw DIssue("T2V 配方或 seed 无效。", code: "workflow.issue.invalidT2VRecipe") }
        let prompt: String
        if let value = context.inputs["prompt"] {
            if let text = value.datum?.text { prompt = text }
            else if let ref = value.datum?.assetReferences.first, ref.kind == .text { prompt = try await readInputText(ref) }
            else { throw DIssue("视频提示输入需要文字。", code: "workflow.issue.videoPromptType") }
        } else { prompt = p["promptText"]?.string ?? "" }
        let input: VideoRequest
        var frames: [PreparedVideoFrame] = []
        // infer waits for the runtime outcome (including cancellation/release).
        defer { for frame in frames { frame.removeIfOwned() } }
        if let recipe = binding.videoRecipe {
            guard context.node.operationID == recipe.operationID else {
                throw DIssue("所选视频模型与此节点的执行配方不同；不会静默替换。", code: "workflow.issue.videoRecipeMismatch")
            }
            let target = try recipe.request(node: context.node, prompt: prompt, seed: seed)
            for port in ["firstFrame", "lastFrame"] {
                guard let value = context.inputs[port] else { continue }
                let frame = try await videoFrame(value, port: port, node: context.node, target: target)
                frames.append(frame)
            }
            input = try recipe.request(node: context.node, prompt: prompt, seed: seed,
                firstFrame: frames.first { $0.port == "firstFrame" }?.reference,
                lastFrame: frames.first { $0.port == "lastFrame" }?.reference)
        } else {
            guard context.node.operationID == "d.video.generate", let capability = session.videoCapability else {
                throw DIssue("指定视频实现尚未准备。", code: "workflow.issue.videoNotPrepared")
            }
            input = VideoRequest(prompt: prompt, negativePrompt: p["negativePrompt"]?.string ?? "",
            width: p["width"]?.integer ?? 256, height: p["height"]?.integer ?? 256, frameCount: p["frameCount"]?.integer ?? 17,
            frameRate: try WorkflowVideoDraftParameters.frameRate(p), steps: p["steps"]?.integer ?? 4,
            guidanceScale: Float(p["guidance"]?.decimal ?? 5), scheduleShift: Float(p["scheduleShift"]?.decimal ?? 5),
            seed: seed, executionProfile: capability.profile,
            adapterOptions: p["loadingStrategy"]?.string == "ssdLayered" ? .wan(streamWeights: true) : nil)
            try capability.validate(input)
        }
        return try await generateMedia(.video(input), mediaType: "video/mp4", parents: context.inputs.values.flatMap { $0.datum?.assetReferences ?? [] },
            binding: binding, context: context, frames: frames)
    }

    private func videoFrame(_ value: WorkflowValue, port: String, node: WorkflowNode,
                            target: VideoRequest) async throws -> PreparedVideoFrame {
        try checkCancellation()
        let ref = try WorkflowExecution.asset(value, kind: .image, port: port, node: node)
        let asset = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref).asset
        let bytes = try await store.workflowData(ref)
        return try await PreparedVideoFrame.make(bytes, asset: asset, original: ref, port: port, target: target)
    }

    private struct PreparedVideoFrame: Sendable {
        let port: String
        let reference: VideoFrameReference
        let file: OwnedVisualPNG
        let details: [String: String]

        static func make(_ bytes: Data, asset: ProjectAsset, original: WorkflowAssetReference,
                         port: String, target: VideoRequest) async throws -> Self {
            try Task.checkCancellation()
            let product = try WorkflowImageProcessor.videoFrame(bytes, mediaType: asset.mediaType,
                metadata: asset.metadata, targetWidth: target.width, targetHeight: target.height)
            try Task.checkCancellation()
            let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("d-frame-\(UUID().uuidString).png")
            let digest = DChecksum.sha256(product.data)
            let reference = VideoFrameReference(url: url, width: product.metadata.width ?? 0,
                height: product.metadata.height ?? 0, byteCount: UInt64(product.data.count), contentSHA256: digest)
            try reference.validate()
            let file = try OwnedVisualPNG(product.data, at: url)
            var details = product.details
            details["originalSHA256"] = original.sha256
            details["originalAssetID"] = original.assetID.uuidString
            details["originalVersion"] = original.version.uuidString
            details["normalizedSHA256"] = digest
            return .init(port: port, reference: reference, file: file, details: details)
        }

        func removeIfOwned() { file.removeIfOwned() }
    }
    public func analyzePitch(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        let binding = try model(for: context)
        let input: PitchAnalysisRequest
        if let graphID = context.graphID {
            input = try await store.prepareWorkflowPitchInput(reference, graphID: graphID, runID: context.stepID)
        } else {
            input = try await store.prepareQuickPitchInput(reference, runID: context.stepID,
                expectedNode: context.node, expectedInputs: context.inputs)
        }
        return try await generateMedia(.pitch(input), mediaType: PitchAnalysisResult.mediaType, parents: [reference], binding: binding, context: context)
    }
    private func generateMedia(_ input: InferenceInput, mediaType: String, parents: [WorkflowAssetReference],
                               binding: WorkflowModelBinding, context: WorkflowExecutionContext,
                               frames: [PreparedVideoFrame] = []) async throws -> WorkflowAssetReference {
        let budget = try context.node.operationID == "d.video.generate"
            ? WorkflowVideoDraftParameters.memoryBudgetBytes(context.node.parameters)
            : WorkflowLanguageMessageForm.memoryBudgetBytes(context.node.parameters)
        let request = InferenceRequest(id: context.stepID, model: binding.reference, input: input,
            memoryBudgetBytes: budget,
            loadingSelection: context.node.parameters["loadingStrategy"]?.string == "automatic" || context.node.parameters["memoryStrategySelection"]?.string == "automatic" ? .automatic : nil)
        let (result, _) = try await infer(request, binding: binding)
        guard result.artifacts.count == 1, let artifact = result.artifacts.first, artifact.mediaType == mediaType else { throw DIssue("模型未交付预期的单个完整媒体。", code: "workflow.issue.incompleteSingleMedia") }
        let data = try await (session.artifactStore ?? store).readWorkflowBackendMedia(artifact, request: request)
        var details = result.metadata.merging(["backend": binding.backendID, "modelIdentity": binding.identity]) { _, new in new }
        for frame in frames {
            for (key, value) in frame.details { details[frame.port + "." + key] = value }
        }
        pending[context.stepID] = Publication(id: UUID(), data: data, mediaType: mediaType, metadata: .init(), parents: parents, request: request,
            details: details)
        return try await publish(context)
    }

    public func readInputText(_ reference: WorkflowAssetReference) async throws -> String {
        let content = try await store.readOnlyAsset(id: reference.assetID, reference: reference)
        guard reference.kind == .text,
              let body = String(data: try content.ordinaryData(requireComplete: true), encoding: .utf8) else {
            throw DIssue("Expected UTF-8 text.", code: "project.failure.textUTF8Incomplete")
        }
        return body
    }
    public func readText(_ reference: WorkflowAssetReference) async throws -> String {
        let content = try await store.workflowLanguageContent(reference)
        guard content.end?.inspectionOnly != true else { throw DIssue("已有内容仅供检查，不能用作运行输入。", code: "partial.inspectionOnly") }
        return content.rawText
    }
    public func verifyAsset(_ reference: WorkflowAssetReference) async throws {
        _ = try await store.workflowData(reference)
        if reference.kind == .text, try await store.workflowLanguageContent(reference).end?.inspectionOnly == true {
            throw DIssue("已有内容仅供检查，不能用作运行输入。", code: "partial.inspectionOnly")
        }
    }

    private func checkRewriteOwner(_ context: WorkflowExecutionContext) throws {
        let owner = publicationContexts[context.stepID]
        guard context.node.operationID == "d.text.rewrite" ||
                owner?.node.operationID == "d.text.rewrite" else { return }
        guard let owner, owner.node == context.node, owner.inputs == context.inputs,
              owner.address == context.address, owner.graphID == context.graphID else {
            throw DIssue("Different frozen call", code: "workflow.issue.noFrozenCallSave")
        }
    }

    private func rewriteFailure(_ raw: WorkflowAssetReference, end: WorkflowLanguageEnd?) -> WorkflowOutputValidationFailure {
        let reason = end.flatMap { $0.interrupted ? $0 : nil } ?? WorkflowLanguageEnd(.invalidOutput)
        return .init(raw: raw, reason: reason.diagnostic ?? reason.cause.rawValue, end: reason)
    }

    private func publish(_ context: WorkflowExecutionContext,
                         retainingPartial: Bool = false) async throws -> WorkflowAssetReference {
        let stored = pending[context.stepID]
        if stored?.languageContent != nil { try checkRewriteOwner(context) }
        let reference = try await publishBytes(context)
        if context.node.operationID == "d.text.rewrite", !retainingPartial,
           let stored, stored.languageContent != nil || stored.mediaType != "text/plain" {
            throw rewriteFailure(reference, end: stored.languageContent?.end)
        }
        return reference
    }

    private func publishBytes(_ context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        guard let content = pending[context.stepID] else { throw DIssue("没有待保存结果。", code: "workflow.issue.noPendingResult") }
        reportProgress(.init("savingResult"))
        do {
            // Freeze the first successfully encoded bytes before the first disk write.
            // A manifest failure must retry exactly the same asset ID and digest.
            let bytes: Data
            if content.data.isEmpty, let language = content.languageContent {
                bytes = try WorkflowTextResponseFile.encode(language)
                pending[context.stepID]?.data = bytes
            } else { bytes = content.data }
            let result: WorkflowPublishedAsset
            if let request = content.request, case .declared(let call) = request.input, call.task == .video {
                result = try await store.publishDeclaredVideo(bytes, request: request, name: context.node.title,
                    parents: content.parents, operationID: context.node.operationID, assetID: content.id, details: content.details)
            } else if let request = content.request, case .video(let expected) = request.input {
                result = try await store.publishWorkflowVideo(data: bytes, expected: expected, name: context.node.title,
                    parents: content.parents, operationID: context.node.operationID, stepID: context.stepID,
                    request: request, details: content.details, assetID: content.id, generatedPrompt: content.generatedPrompt)
            } else {
                result = try await store.publishWorkflowAsset(data: bytes, mediaType: content.mediaType,
                    metadata: content.metadata, name: context.node.title, parents: content.parents,
                    operationID: context.node.operationID, stepID: context.stepID, request: content.request,
                    details: content.details, assetID: content.id, checkpoint: publicationCheckpoint,
                    generatedPrompt: content.generatedPrompt)
            }
            pending.removeValue(forKey: context.stepID)
            imageCandidateParents.removeValue(forKey: context.stepID)
            return result.record.reference
        } catch {
            if ["audio/wav", "video/mp4", PitchAnalysisResult.mediaType].contains(content.mediaType) {
                // A corrupt artifact or cancelled decode will not become valid by retrying the disk.
                let retryable: Bool
                switch error {
                case ProjectStoreError.io, AudioMediaError.io, VideoInspectionError.io: retryable = true
                default: retryable = false
                }
                if !retryable { pending.removeValue(forKey: context.stepID); throw error }
            }
            throw WorkflowSaveFailure(cause: error, languageEnd: content.languageContent?.end)
        }
    }
    public func publishText(_ text: String, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] == nil {
            pending[context.stepID] = Publication(id: UUID(), data: Data(text.utf8), mediaType: "text/plain",
                metadata: .init(), parents: parents, request: nil, details: ["encoding": "UTF-8"])
        }
        return try await publish(context)
    }
    public func rewriteText(_ text: String, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] != nil { return try await publish(context) }
        guard let binding = bindings[context.node.id], binding.identity == context.node.parameters["modelID"]?.string else {
            throw DIssue("文字模型未绑定到本次运行。", code: "workflow.issue.textModelNotBound")
        }
        try validate(binding: binding, node: context.node)
        let p = context.node.parameters
        if binding.textCapability?.profile == TextExecutionCapability.qwen35VLMProfile ||
            binding.textCapability?.module != nil {
            try checkCancellation()
            reportProgress(.init("rewritingPreview"))
            let instruction = p["instruction"]?.string ?? ""
            let task = "Rewrite the selected passage according to the instruction. Return only the replacement text.\n\nInstruction:\n\(instruction)\n\nSelected passage:\n\(text)"
            return try await withLanguageRequest(task: task, content: nil, context: context, binding: binding) { request in
                try await generateLanguage(request: request, binding: binding,
                    context: context, preserved: [], rewriteParents: parents)
            }
        }
        let settings = TextGenerationSettings(maximumPromptTokens: p["maximumPromptTokens"]?.integer ?? 2048,
            maximumOutputTokens: p["maximumOutputTokens"]?.integer ?? 128)
        let editor = TextDraftSession(document: try TextDraftDocument(text: text, generationSettings: settings),
                                      engine: session.engine, backendID: binding.backendID)
        textSession = editor
        defer {
            if let record = editor.executionRecord {
                recordedExecutions = recordedExecutions.mergingExecutionRecords([record])
            }
            textSession = nil
        }
        let selection = try editor.selection(inUTF16: NSRange(location: 0, length: text.utf16.count))
        try checkCancellation()
        reportProgress(.init("rewritingPreview"))
        do {
            try await editor.requestRewrite(selection: selection, instruction: p["instruction"]?.string ?? "",
                model: binding.reference, temperature: Float(p["temperature"]?.decimal ?? 0.7), topP: Float(p["topP"]?.decimal ?? 0.95),
                loadingStrategy: try WorkflowLanguageMessageForm.loadingStrategy(p),
                memoryBudgetBytes: try WorkflowLanguageMessageForm.memoryBudgetBytes(p),
                loadingSelection: p["loadingStrategy"] == .text("automatic") ? .automatic : nil)
        } catch TextDraftError.noAcceptableCandidate {
            guard let (request, result) = editor.rejectedRewrite else { throw TextDraftError.noAcceptableCandidate }
            let truncated = result.metadata["stopReason"] == "length" || result.textResponse?.finishReason == .length
            let end = WorkflowLanguageEnd(truncated ? .length : .invalidOutput)
            let content = WorkflowLanguageContent(rawText: result.textResponse?.rawText ?? editor.partialText,
                response: result.textResponse, end: end)
            guard !content.rawText.isEmpty else { throw TextDraftError.noAcceptableCandidate }
            lastLanguageContent = (context.stepID, content)
            languageContentChanged(context.stepID, content)
            pending[context.stepID] = Publication(id: UUID(), data: Data(), mediaType: WorkflowTextResponseFile.mediaType,
                metadata: .init(), parents: parents, request: request,
                details: ["modelIdentity": binding.identity, "backend": binding.backendID], languageContent: content)
            do { return try await publish(context) }
            catch var error as WorkflowSaveFailure { error.languageEnd = end; throw error }
        }
        try checkCancellation()
        guard let candidate = editor.candidate else { throw DIssue("后端没有返回可发布文字。", code: "workflow.issue.missingPublishableText") }
        pending[context.stepID] = Publication(id: UUID(), data: Data(candidate.replacement.utf8), mediaType: "text/plain",
            metadata: .init(), parents: parents, request: candidate.request,
            details: try candidate.executionDetails()
                .merging(["modelIdentity": binding.identity]) { _, actual in actual })
        return try await publish(context)
    }

    public func generateImages(prompt: String, reference: WorkflowAssetReference?, context: WorkflowExecutionContext) async throws -> [WorkflowCandidate] {
        let project = await store.snapshot()
        let owner = ImageCallOwner(projectID: project.id, instanceID: project.effectiveInstanceID,
            node: context.node, inputs: context.inputs, address: context.address, graphID: context.graphID,
            prompt: prompt, reference: reference)
        if let original = imageCallOwners[context.stepID], original != owner {
            throw DIssue("待保存候选不属于此项目、运行或冻结调用；未发布到其他目标。", code: "workflow.issue.candidateSaveTargetMismatch")
        }
        let p = context.node.parameters
        guard let seed = UInt64(p["seed"]?.string ?? ""), let count = p["count"]?.integer, (1...8).contains(count) else { throw DIssue("候选数量或 seed 无效。", code: "workflow.issue.invalidCandidateCountSeed") }
        var items = candidateProgress[context.stepID] ?? context.retryCandidates ?? (0..<count).map { offset in
            WorkflowCandidate(seed: String(seed &+ UInt64(offset)))
        }
        guard items.count == count else { throw DIssue("候选重试数量与原快照不符。", code: "workflow.issue.candidateRetryCountMismatch") }
        guard items.allSatisfy({ pending[$0.attemptID] == nil || imageCandidateParents[$0.attemptID] == context.stepID }) else {
            throw DIssue("待保存候选属于另一调用，未发布。", code: "workflow.issue.candidateCallMismatch")
        }
        let references = try context.inputs["ref"].map {
            try WorkflowPortDefinition("ref", "", kinds: [.image, .list], required: false, assetListKind: .image).resolveAssets($0)
        } ?? reference.map { [$0] } ?? []
        let autoFit = p["referenceAutoFit"]?.flag ?? false
        let quick = context.graphID == nil
        let hasRetainedResults = items.contains { pending[$0.attemptID] != nil }
        if !hasRetainedResults, items.contains(where: { $0.asset == nil }) {
            try await store.preflightWorkflowImageReferences(references, autoFit: autoFit, quick: quick)
        }
        imageCallOwners[context.stepID] = owner
        candidateProgress[context.stepID] = items
        try await candidatesChanged(context.stepID, items)
        let parents = context.inputs.values.flatMap { $0.datum?.assetReferences ?? [] }
        // Save every already-generated candidate first, even if an earlier index
        // still needs inference. Store validates the live destination on publication.
        for i in items.indices where items[i].asset == nil && pending[items[i].attemptID] != nil {
            try checkCancellation()
            let old = items[i]
            do {
                let asset = try await publish(.init(node: context.node, stepID: old.attemptID, inputs: context.inputs))
                items[i] = .init(id: old.id, attemptID: old.attemptID, asset: asset, seed: old.seed)
            } catch {
                items[i].error = error.localizedDescription; items[i].errorCode = DIssue.presentation(for: error)?.code; items[i].errorArguments = DIssue.presentation(for: error)?.arguments
                candidateProgress[context.stepID] = items
                throw error
            }
            candidateProgress[context.stepID] = items
            try await candidatesChanged(context.stepID, items)
        }
        if hasRetainedResults, items.contains(where: { $0.asset == nil }) {
            try await store.preflightWorkflowImageReferences(references, autoFit: autoFit, quick: quick)
        }
        for i in items.indices {
            if items[i].asset != nil { continue }
            try checkCancellation()
            reportProgress(.init("generatingCandidate", ["index": String(i + 1), "count": String(count)]))
            let old = items[i]
            let attempt = pending[old.attemptID] == nil && old.error != nil ? UUID() : old.attemptID
            let itemContext = WorkflowExecutionContext(node: context.node, stepID: attempt, inputs: context.inputs)
            let binding: WorkflowModelBinding
            do {
                if bindings[context.node.id] == nil {
                    let identity = context.node.parameters["modelID"]?.string ?? ""
                    guard !identity.isEmpty else { throw DIssue("请为节点选择模型。", nodeID: context.node.id, code: "workflow.validation.nodeModelSelectionRequired") }
                    try requireSupply(context.node, identity: identity)
                    let acquired = try await planBinding(.image, identity)
                    bindings[context.node.id] = acquired
                }
                binding = try model(for: context)
                try checkCancellation()
            } catch is CancellationError { throw CancellationError() }
            catch {
                let incomplete = DIssue("候选尚未全部完成（已保存 \(items.filter { $0.asset != nil }.count)/\(count)）；缺少的候选仍需原模型：\(error.localizedDescription)", nodeID: context.node.id,
                    code: "workflow.validation.candidatesIncomplete",
                    arguments: ["savedCount": String(items.filter { $0.asset != nil }.count), "totalCount": String(count)]
                        .merging(DIssue.presentation(for: error).map { issue in
                            ["causeCode": issue.code ?? "unknown"].merging((issue.arguments ?? [:]).reduce(into: [String: String]()) { $0["cause." + $1.key] = $1.value }) { _, value in value }
                        } ?? ["causeDomain": (error as NSError).domain, "causeNumber": String((error as NSError).code)]) { _, value in value })
                items[i] = .init(id: old.id, attemptID: attempt, error: incomplete.localizedDescription, seed: old.seed, errorCode: incomplete.code, errorArguments: incomplete.arguments)
                candidateProgress[context.stepID] = items
                try await candidatesChanged(context.stepID, items)
                throw incomplete
            }
            do {
                if pending[attempt] == nil {
                    let prepared = try await store.prepareWorkflowImageReferences(references, runID: attempt,
                        autoFit: autoFit, quick: quick)
                    guard let recipe = binding.imageRecipe else { throw DIssue("此图像实现缺少执行配方。", code: "workflow.issue.imageRecipeMissing") }
                    let input = try recipe.request(node: context.node, prompt: prompt, seed: UInt64(old.seed)!, references: prepared.inputs)
                    let request = InferenceRequest(id: attempt, model: binding.reference, input: .image(input),
                        memoryBudgetBytes: try WorkflowLanguageMessageForm.memoryBudgetBytes(p),
                        loadingSelection: p["loadingStrategy"]?.string == "automatic" ? .automatic : nil)
                    try checkCancellation()
                    let run = try await session.engine.submit(request, backendID: binding.backendID)
                    activeRun = run
                    activity.beginRequest(request.id, cancelling: cancelled)
                    if cancelled { await run.cancel() }
                    var streamFailure: Error?
                    do {
                        for try await event in run.events {
                            if cancelled || Task.isCancelled { await run.cancel() }
                            if case .progress(let completed, let total) = event,
                               let message = WorkflowProgressMessage(completed: completed, total: total, candidate: (i + 1, count)) {
                                reportGeneration(message, requestID: request.id)
                            }
                        }
                    } catch { streamFailure = error; await run.cancel() }
                    let outcome = await run.outcome(); activeRun = nil
                    await retainExecutionRecord(run)
                    if case .failed(let failure) = outcome {
                        switch failure {
                        case .inputIntegrityChanged, .resourceCleanupUnconfirmed, .memoryPressureStopped: throw failure
                        default: break
                        }
                    }
                    try checkCancellation()
                    if let streamFailure { throw streamFailure }
                    let result: InferenceResult
                    switch outcome {
                    case .completed(let value): result = value
                    case .cancelled: throw CancellationError()
                    case .failed(let failure): throw failure
                    }
                    guard result.artifacts.count == 1, let artifact = result.artifacts.first, artifact.mediaType == "image/png" else {
                        throw DIssue("后端未交付单张完整 PNG。", code: "workflow.issue.incompletePNG")
                    }
                    let data = try await (session.artifactStore ?? store).readWorkflowBackendImage(artifact, runID: attempt)
                    let metadata = MediaMetadata(width: input.width, height: input.height, bitDepth: 8, colorSpace: "sRGB")
                    let details = result.metadata.filter { !$0.key.hasPrefix("image.reference.") }.merging(
                        ["backend": binding.backendID, "modelIdentity": binding.identity]) { _, actual in actual }
                    pending[attempt] = Publication(id: UUID(), data: data, mediaType: "image/png", metadata: metadata,
                        parents: parents, request: request,
                        details: details.merging(ImageReferenceFit.record(prepared.fits)) { _, actual in actual })
                    imageCandidateParents[attempt] = context.stepID
                }
                let asset = try await publish(itemContext)
                items[i] = WorkflowCandidate(id: old.id, attemptID: attempt, asset: asset, seed: old.seed)
            } catch is CancellationError {
                items[i] = WorkflowCandidate(id: old.id, attemptID: attempt, error: "已取消", seed: old.seed, errorCode: "workflow.stepStatus.cancelled")
                candidateProgress[context.stepID] = items
                throw CancellationError()
            } catch let failure as WorkflowSaveFailure {
                items[i] = WorkflowCandidate(id: old.id, attemptID: attempt, error: failure.localizedDescription, seed: old.seed, errorCode: "workflow.status.pendingSave", errorArguments: nil)
                candidateProgress[context.stepID] = items
                throw failure
            } catch {
                items[i] = WorkflowCandidate(id: old.id, attemptID: attempt, error: error.localizedDescription, seed: old.seed, errorCode: DIssue.presentation(for: error)?.code, errorArguments: DIssue.presentation(for: error)?.arguments)
                if let failure = error as? InferenceFailure {
                    switch failure {
                    case .inputIntegrityChanged, .resourceCleanupUnconfirmed, .memoryPressureStopped:
                        candidateProgress[context.stepID] = items
                        // Persist through the actual history consumer before surfacing
                        // the authoritative failure. Never start another unsafe attempt.
                        do { try await candidatesChanged(context.stepID, items) }
                        catch {
                            if let combined = WorkflowImageHistoryFailure(failure: failure, saving: error) { throw combined }
                            throw error
                        }
                        throw failure
                    default: break
                    }
                }
            }
            candidateProgress[context.stepID] = items
            // Each successful candidate is durable before starting the next expensive attempt.
            try await candidatesChanged(context.stepID, items)
        }
        candidateProgress.removeValue(forKey: context.stepID)
        imageCallOwners.removeValue(forKey: context.stepID)
        return items
    }
    /// Save-only recovery for the Quick caller. This path never resolves a model or submits inference.
    public func retryQuickPublications(_ context: WorkflowExecutionContext) async throws -> [String: WorkflowValue] {
        if registry.operation(context.node.operationID)?.definition.usesImageCandidates == true {
            guard var items = candidateProgress[context.stepID] else { throw DIssue("没有待保存的候选记录。", code: "workflow.issue.noPendingCandidate") }
            for index in items.indices {
                let old = items[index]
                if pending[old.attemptID] != nil {
                    let ref = try await publish(.init(node: context.node, stepID: old.attemptID, inputs: context.inputs))
                    items[index] = .init(id: old.id, attemptID: old.attemptID, asset: ref, seed: old.seed)
                    candidateProgress[context.stepID] = items
                } else if old.asset == nil, old.error == nil {
                    items[index].error = "尚未执行；保存恢复不会自动开始新的推理。"; items[index].errorCode = "workflow.candidate.notExecutedDuringSaveRetry"
                }
            }
            return ["output": .collection(items)]
        }
        if context.node.operationID == "d.text.rewrite" {
            guard context.address == nil, context.graphID == nil else {
                throw DIssue("Different frozen call", code: "workflow.issue.noFrozenCallSave")
            }
            try checkRewriteOwner(context)
            return ["output": .asset(try await publish(context))]
        }
        if DeclaredModel.route(context.node.operationID) != nil {
            guard let frozen = publicationContexts[context.stepID], frozen.node == context.node,
                  frozen.inputs == context.inputs, frozen.graphID == context.graphID,
                  frozen.address == context.address else {
                throw DIssue("Different frozen call", code: "workflow.issue.noFrozenCallSave")
            }
            return ["output": .asset(try await publish(context))]
        }
        guard WorkflowModelRoutes.isLanguage(context.node.operationID) || ([WorkflowModelRoutes.ace, "d.music.generate", "d.video.generate", "d.music.pitch"]
            + ExternalVideoExecutionProfile.allCases.map { WorkflowVideoRecipe(profile: $0).operationID }).contains(context.node.operationID) else {
            throw DIssue("此操作不支持快速保存恢复。", code: "workflow.issue.quickSaveUnsupported")
        }
        let ref = try await publish(context)
        if context.node.operationID == "d.music.pitch" {
            let input = try WorkflowExecution.inputAsset("input", kind: .audio, context: context)
            let result = try JSONDecoder().decode(PitchAnalysisResult.self, from: await readData(ref))
            return try WorkflowMusicOperations.pitchOutputs(input: input, reference: ref, result: result)
        }
        if WorkflowModelRoutes.isLanguage(context.node.operationID) {
            return try await WorkflowLanguageOperations.outputs(raw: ref, node: context.node, services: self)
        }
        return ["output": .asset(ref)]
    }

    public func retainedCandidates(stepID: UUID) -> [WorkflowCandidate]? { candidateProgress[stepID] }

    public func transformImage(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference {
        if pending[context.stepID] == nil {
            let data = try await store.workflowData(reference)
            let operation = context.node.operationID, parameters = context.node.parameters
            let product = try await Task.detached { try WorkflowImageProcessor.process(data, operationID: operation, parameters: parameters) }.value
            pending[context.stepID] = Publication(id: UUID(), data: product.data, mediaType: product.mediaType,
                metadata: product.metadata, parents: [reference], request: nil, details: product.details)
        }
        return try await publish(context)
    }
    // Creating a child needs both write and search permission on the directory.
    // This is a preflight only. The store still checks the opened directory identity.
    nonisolated static func canPublishExport(to directory: URL) -> Bool {
        FileManager.default.isWritableFile(atPath: directory.path) && Darwin.access(directory.path, X_OK) == 0
    }

    public func export(_ value: WorkflowValue, context: WorkflowExecutionContext) async throws -> WorkflowExportReceipt {
        try checkCancellation()
        guard let destination else { throw DIssue("请先选择导出文件夹。", code: "workflow.issue.exportGrantRequired") }
        // Without a historical destination an old bound call may only reconcile
        // an existing matching receipt. It cannot publish into a newly chosen folder.
        let verifyOnly = context.recoveringBoundStep && (capturedDestination == nil || confirmedExportStep != context.stepID)
        guard let grant = destinationIdentity, capturedDestination == nil || capturedDestination == grant,
              !requiresCapturedDestination || capturedDestination != nil || context.recoveringBoundStep,
              grant == (try? WorkflowDirectoryIdentity.read(destination)),
              verifyOnly || Self.canPublishExport(to: destination) else {
            throw DIssue("Choose the original destination.", code: "workflow.issue.verifyExportDestination")
        }
        let format = context.node.parameters["format"]?.string ?? "auto"
        guard ["auto", "json", "midi"].contains(format) else { throw DIssue("导出格式不支持。", code: "workflow.issue.exportFormatUnsupported") }
        if format != "auto" {
            let datum: WorkflowDatum
            switch value {
            case .data(let data): datum = data
            case .asset(let ref): datum = .asset(ref)
            case .collection:
                throw DIssue("候选集合请先转换为有类型的列表或选择一个结果；未忽略格式选择。", code: "workflow.issue.exportCollectionSelection")
            case .receipt: throw DIssue("回执不是可导出内容。", code: "workflow.issue.receiptNotExportable")
            }
            return try await store.exportWorkflowDatum(datum, format: format,
                name: context.node.parameters["fileName"]?.string ?? creationText("workflow.creation.defaultExport", "Result"), exportID: context.stepID, directory: destination, verifyOnly: verifyOnly, expectedDirectory: grant)
        }
        let refs: [WorkflowAssetReference]
        switch value {
        case .asset(let ref): refs = [ref]
        case .collection(let candidates):
            guard candidates.allSatisfy({ $0.asset != nil }), !candidates.isEmpty else { throw DIssue("含失败候选的集合不能直接导出；先明确选择成功结果。", code: "workflow.issue.exportFailedCandidates") }
            refs = candidates.compactMap(\.asset)
        case .data(let datum):
            if case .asset(let reference) = datum, context.node.parameters["format"]?.string != "json" && context.node.parameters["format"]?.string != "midi" { refs = [reference] }
            else {
                return try await store.exportWorkflowDatum(datum, format: context.node.parameters["format"]?.string ?? "json",
                    name: context.node.parameters["fileName"]?.string ?? creationText("workflow.creation.defaultExport", "Result"), exportID: context.stepID, directory: destination, verifyOnly: verifyOnly, expectedDirectory: grant)
            }
        case .receipt: throw DIssue("回执不是可导出媒体。", code: "workflow.issue.receiptNotMedia")
        }
        return try await store.exportWorkflowAssets(refs, name: context.node.parameters["fileName"]?.string ?? creationText("workflow.creation.defaultExport", "Result"),
            exportID: context.stepID, directory: destination, verifyOnly: verifyOnly, expectedDirectory: grant)
    }
}
