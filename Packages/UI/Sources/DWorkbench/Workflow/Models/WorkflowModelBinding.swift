import DInference
import Foundation

private func modelRecipeMismatch() -> DIssue {
    DIssue(code: "workflow.issue.modelRecipeMismatch")
}

/// A selection is advisory. Lease acquisition, file integrity and the
/// inference memory plan remain mandatory for every submitted operation.
public struct WorkflowModelResolution: Sendable, Equatable {
    public enum Source: Sendable { case manual, project, quick, unique, unresolved }
    public enum Blocker: Sendable { case unavailable, unsupported, withdrawn, multipleInstallations, ambiguous, notInstalled }
    public let identity: String?
    public let installation: ModelID?
    public let source: Source
    public let blocker: Blocker?
    public var isAutomatic: Bool { blocker == nil && [.project, .quick, .unique].contains(source) }

    public var blockerCode: String? {
        switch blocker {
        case .multipleInstallations: "modelManagement.multipleFiles"
        case .ambiguous: "workflow.validation.nodeModelSelectionRequired"
        case .notInstalled: "state.failure.installedModelRequiredForNode"
        case .unavailable: "state.model.installationUnavailable"
        case .unsupported: "workflow.validation.nodeModelUnavailable"
        case .withdrawn: "model.availability.notInThisVersion"
        case nil: nil
        }
    }

    static func resolve(manual: String?, project: String?, quick: String?,
                        compatible: Set<String>, installations: [String: [ModelID]],
                        selected: [String: ModelID], unavailable: Set<String>, verifiedLegacy: Set<String> = []) -> Self {
        func offered(_ id: String) -> Bool { WorkbenchModelAvailability.offers(configurationIdentity: id) }
        func choice(_ id: String, source: Source) -> Self {
            let files = installations[id] ?? []
            let exact = selected[id] ?? (files.count == 1 ? files.first : nil)
            let blocker: Blocker?
            if !offered(id) { blocker = .withdrawn }
            else if !compatible.contains(id) { blocker = .unsupported }
            else if let exact, !files.contains(exact) { blocker = .unavailable }
            else if files.count > 1 && exact == nil { blocker = .multipleInstallations }
            else if unavailable.contains(id) { blocker = .unavailable }
            else if files.isEmpty && !verifiedLegacy.contains(id) { blocker = .notInstalled }
            else { blocker = nil }
            return .init(identity: id, installation: exact, source: source, blocker: blocker)
        }
        if let manual, !manual.isEmpty { return choice(manual, source: .manual) }
        if let project, !project.isEmpty { return choice(project, source: .project) }
        if let quick, !quick.isEmpty, compatible.contains(quick) || !offered(quick) { return choice(quick, source: .quick) }
        let supplied = compatible.filter(offered)
        if !compatible.isEmpty && supplied.isEmpty {
            return .init(identity: nil, installation: nil, source: .unresolved, blocker: .withdrawn)
        }
        let eligible = supplied.filter { (installations[$0]?.isEmpty == false || verifiedLegacy.contains($0)) && !unavailable.contains($0) }
        if eligible.isEmpty && !supplied.isDisjoint(with: unavailable) {
            return .init(identity: nil, installation: nil, source: .unresolved, blocker: .unavailable)
        }
        guard eligible.count == 1, let only = eligible.first else {
            return .init(identity: nil, installation: nil, source: .unresolved,
                         blocker: eligible.isEmpty ? .notInstalled : .ambiguous)
        }
        let candidate = choice(only, source: .unique)
        if let reason = candidate.blocker {
            return .init(identity: nil, installation: nil, source: .unresolved, blocker: reason)
        }
        return candidate
    }
}

public struct WorkflowModelChoice: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: WorkflowModelKind
    public let displayName: String
    public let displayNameKey: String?
    public init(id: String, kind: WorkflowModelKind, displayName: String, displayNameKey: String? = nil) {
        self.id = id; self.kind = kind; self.displayName = displayName
        self.displayNameKey = displayNameKey
    }
}

/// The selected adapter supplies its request recipe. Generic services do not guess a
/// reference profile from a visible page or another model's capability.
public struct WorkflowImageRecipe: Sendable {
    private(set) var capability: ImageExecutionCapability?
    private let check: @Sendable (WorkflowNode, Bool) throws -> Void
    public func preflight(node: WorkflowNode, hasReference: Bool) throws {
        try check(node, hasReference)
    }
    private let make: @Sendable (WorkflowNode, String, UInt64, [ImageReference]) throws -> ImageRequest
    /// Compatibility for existing one-image adapters. Never silently drops extra references.
    public init(make: @escaping @Sendable (WorkflowNode, String, UInt64, ImageReference?) throws -> ImageRequest) {
        self.check = { _, _ in }
        self.make = { node, prompt, seed, references in
            guard references.count <= 1 else { throw DIssue(code: "workflow.issue.legacySingleReferenceImage") }
            return try make(node, prompt, seed, references.first)
        }
    }
    public init(preflight: @escaping @Sendable (WorkflowNode, Bool) throws -> Void = { _, _ in },
                ordered: @escaping @Sendable (WorkflowNode, String, UInt64, [ImageReference]) throws -> ImageRequest) {
        check = preflight
        make = ordered
    }
    public func request(node: WorkflowNode, prompt: String, seed: UInt64, reference: ImageReference?) throws -> ImageRequest {
        try check(node, reference != nil)
        return try make(node, prompt, seed, reference.map { [$0] } ?? [])
    }
    public func request(node: WorkflowNode, prompt: String, seed: UInt64, references: [ImageReference]) throws -> ImageRequest {
        try check(node, !references.isEmpty)
        return try make(node, prompt, seed, references)
    }
    public static func klein(capability: ImageExecutionCapability) -> Self {
        configured(capability: capability, reference: ImageExecutionCapability.referenceKlein4B.profile, steps: 4, guidance: 1)
    }
    public static func fluxDev(capability: ImageExecutionCapability) -> Self {
        configured(capability: capability, reference: nil, steps: 50, guidance: 4)
    }
    public static func configured(capability: ImageExecutionCapability, reference: ExecutionProfileReference?,
                                  schema: EngineTaskSchema) throws -> Self {
        guard schema.task == .image,
              case let .number(value) = schema.parameters.first(where: { $0.id == "steps" })?.default,
              let steps = Int(value.description),
              case let .number(scale) = schema.parameters.first(where: { $0.id == "guidance" })?.default,
              let guidance = Float(scale.description), guidance.isFinite else { throw modelRecipeMismatch() }
        return configured(capability: capability, reference: reference, steps: steps, guidance: guidance)
    }
    private static func configured(capability: ImageExecutionCapability, reference: ExecutionProfileReference?,
                                   steps: Int, guidance: Float) -> Self {
        var recipe = Self(ordered: { node, prompt, seed, references in
            let p = node.parameters
            let rawLoading = p["loadingStrategy"]?.string ?? "staged"
            guard let loading = ImageLoadingStrategy(rawValue: rawLoading == "automatic" ? "staged" : rawLoading) else {
                throw DIssue(code: "workflow.issue.imageLoadingUnsupported")
            }
            let profile: ExecutionProfileReference
            if let saved = p["projectImageProfile"] {
                guard let identifier = saved.string, let revision = p["projectImageProfileRevision"]?.integer,
                      revision > 0 else { throw modelRecipeMismatch() }
                let base = ExecutionProfileReference(identifier: identifier, revision: revision)
                guard let reference, [ImageExecutionCapability.verified512.profile, capability.profile, reference].contains(base) else {
                    throw modelRecipeMismatch()
                }
                profile = references.isEmpty ? base : reference
            } else {
                profile = references.isEmpty ? capability.profile : (reference ?? capability.profile)
            }
            let value = ImageRequest(prompt: prompt, width: p["width"]?.integer ?? 512,
                height: p["height"]?.integer ?? 512, steps: p["steps"]?.integer ?? steps,
                guidanceScale: p["guidance"]?.decimal.map { Float($0) } ?? guidance, seed: seed,
                executionProfile: profile,
                referenceImages: references.isEmpty ? nil : references, loadingStrategy: loading)
            try capability.validate(value)
            return value
        })
        recipe.capability = capability
        return recipe
    }
}

/// Static App injection for installed implementations. No discovery, download or model load.
/// Identity is a fixed model-resource revision, operationID is the shared Quick/Canvas contract.
public struct WorkflowModelAdapter: Sendable {
    public let kind: WorkflowModelKind
    public let modelRevision: String
    public var identity: String {
        if let route = DeclaredModel.route(operationID), route.kind == kind,
           route.model.executionRevision == modelRevision && route.model.engine.id == backendID {
            return route.identity
        }
        return kind.rawValue + ":" + modelRevision
    }
    public let operationID: String
    public let title: String
    public let backendID: String
    public let textCapability: TextExecutionCapability?
    public let imageRecipe: WorkflowImageRecipe?
    public let validateModel: @Sendable (URL) async throws -> ModelReference
    public init(kind: WorkflowModelKind, modelRevision: String, operationID: String, title: String,
                backendID: String, textCapability: TextExecutionCapability? = nil, imageRecipe: WorkflowImageRecipe? = nil,
                validateModel: @escaping @Sendable (URL) async throws -> ModelReference) {
        self.kind = kind; self.modelRevision = modelRevision; self.operationID = operationID
        self.title = title; self.backendID = backendID; self.textCapability = textCapability
        self.imageRecipe = imageRecipe
        // A validator for a different revision or engine cannot establish
        // readiness. Keep the original validator for legacy adapters.
        let module = CompiledTextRegistration.identity(kind.rawValue + ":" + modelRevision)
        if module != nil || CompiledTextRegistration.operation(operationID) != nil {
            self.validateModel = { directory in
                guard let module, imageRecipe == nil,
                      module.acceptsAdapter(operationID: operationID, backendID: backendID, capability: textCapability) else {
                    throw modelRecipeMismatch()
                }
                let reference = try await validateModel(directory)
                guard reference.revision == module.revision else {
                    throw modelRecipeMismatch()
                }
                return reference
            }
        } else {
            self.validateModel = validateModel
        }
    }
}

extension CompiledTextRegistration {
    // Rewrite is an additional request on the same adapter, never its primary operation.
    func acceptsAdapter(operationID: String, backendID: String, capability: TextExecutionCapability?) -> Bool {
        offered && operation == operationID && self.backendID == backendID && self.capability == capability
    }
}

@MainActor public struct WorkflowModelBinding {
    public let installationID: ModelID?
    public let identity: String
    public let reference: ModelReference
    public let backendID: String
    public let operationID: String?
    public let textCapability: TextExecutionCapability?
    public let imageRecipe: WorkflowImageRecipe?
    public let videoRecipe: WorkflowVideoRecipe?
    let validateLegacyReference: @MainActor (_ missingLocation: Bool) async throws -> Void
    public let release: @MainActor () async -> Void
    public init(identity: String, reference: ModelReference, backendID: String, installationID: ModelID? = nil,
                operationID: String? = nil, textCapability: TextExecutionCapability? = nil,
                imageRecipe: WorkflowImageRecipe? = nil,
                videoRecipe: WorkflowVideoRecipe? = nil,
                validateLegacyReference: @escaping @MainActor (Bool) async throws -> Void = { _ in },
                release: @escaping @MainActor () async -> Void = {}) {
        self.validateLegacyReference = validateLegacyReference
        self.installationID = installationID
        self.identity = identity; self.reference = reference; self.backendID = backendID
        self.operationID = operationID; self.textCapability = textCapability
        self.imageRecipe = imageRecipe; self.videoRecipe = videoRecipe; self.release = release
    }
}

extension WorkflowModelBinding {
    /// Both standalone documents and workflow analysis freeze the exact
    /// installed declaration. A folder bookmark is never an installation.
    /// Only the effective installation held for this task can supply a schema.
    func installedDeclaration(for task: EngineTask) throws -> EngineDeclaration {
        // A selected resource can own a different prepared execution copy.
        // The execution revision belongs to its lease, not to the source ID.
        guard reference.installationID != nil else {
            throw InferenceFailure.inputIntegrityChanged("Changed installation binding")
        }
        let kind = WorkflowModelKind(engineTask: task)
        let candidates = DeclaredModel.supplied.filter {
            $0.offered && $0.commandOnly != true && $0.engine.id == backendID &&
            $0.executionRevision == reference.revision && $0.tasks.contains { $0.task == task } &&
            identity == kind.rawValue + ":" + $0.workflowRevision
        }
        guard candidates.count == 1, let spec = candidates.first else {
            throw DIssue(code: "workflow.issue.modelIdentityMismatch")
        }
        return spec
    }

    @MainActor
    func freezeMedia(_ input: InferenceInput,
                             context: WorkflowExecutionContext) throws -> InferenceRequest {
        let budget = try context.node.operationID == "d.video.generate"
            ? WorkflowVideoDraftParameters.memoryBudgetBytes(context.node.parameters)
            : WorkflowLanguageMessageForm.memoryBudgetBytes(context.node.parameters)
        return try InferenceRequest.freeze(id: context.stepID, model: reference, input: input,
            memoryBudgetBytes: budget,
            loadingSelection: context.node.parameters["loadingStrategy"]?.string == "automatic" || context.node.parameters["memoryStrategySelection"]?.string == "automatic" ? .automatic : nil)
    }

    /// Validate against the selected operation and the exact execution lease.
    /// An engine may register several backends with different runtime identifiers.
    func installedMedia(_ request: InferenceRequest, in session: WorkbenchSession,
                        operation: String, root: URL) throws -> InferenceRequest {
        guard reference.installationID != nil || installationID != nil else { return request }
        // Sessions using only injected, typed backends have no engine catalog.
        guard !session.mediaBindings.isEmpty else { return request }
        let rejected = InferenceFailure.inputIntegrityChanged("Changed media installation")
        let rows = ModelCatalog.publicInventory.filter { $0.workflowIdentity == identity && $0.workflowProfileID == operation }
        guard reference.installationID != nil, request.model == reference,
              operationID == operation, rows.count == 1, let spec = rows.first?.availableDeclaration,
              spec.executionRevision == reference.revision,
              let adapter = session.mediaBindings[spec.id], adapter.backendID == backendID else { throw rejected }
        let projected = try adapter.project(request)
        guard Self.preservesMediaInputs(request.input, in: projected),
              projected.modelID == spec.id, projected.task.capability == request.input.capability,
              projected.method == request.explicitLowMemoryMethod, projected.outputDirectory.standardizedFileURL.path == root.standardizedFileURL.path
        else { throw rejected }
        var fields = projected.parameters
        if let seed = projected.seed { fields["seed"] = .number(Decimal(seed)) }
        let call = try spec.invocation(for: projected.task, inputs: projected.inputs, parameters: fields,
                                      method: projected.method, outputDirectory: root.reservingOutput(for: request.id))
        guard call.inputs == projected.inputs, call.parameters == projected.parameters, call.seed == projected.seed else { throw rejected }
        return try InferenceRequest.freeze(id: request.id, model: reference, input: .declared(call),
            memoryBudgetBytes: request.memoryBudgetBytes, priority: request.priority, loadingSelection: request.loadingSelection)
    }

    // Checking a declaration against its own reconstruction alone cannot detect
    // a binding that silently rewrote the input before the declaration was made.
    private static func preservesMediaInputs(_ source: InferenceInput, in call: EngineInvocation) -> Bool {
        guard let prompts = call.inputs["prompt"], prompts.count == 1, case .text(let prompt) = prompts[0]
        else { return false }
        switch source {
        case .video(let video):
            return call.seed == video.seed && prompt.utf8.elementsEqual(video.prompt.utf8)
                && call.inputs["firstFrame"] == video.firstFrame.map { [.frame($0)] }
                && call.inputs["lastFrame"] == video.lastFrame.map { [.frame($0)] }
        case .audio(let audio):
            return call.seed == audio.seed && prompt.utf8.elementsEqual(audio.prompt.utf8)
                && call.inputs["sourceAudio"] == audio.source.map { [.audioSource($0)] }
        default: return false
        }
    }

    func noteCall(_ input: AudioRequest, under root: URL, owner: UUID) throws -> EngineInvocation? {
        guard reference.installationID != nil || installationID != nil else { return nil }
        guard installationID == nil || installationID?.rawValue == reference.installationID else {
            throw InferenceFailure.inputIntegrityChanged("Changed music installation")
        }
        return try installedDeclaration(for: .music).noteInvocation(input, directory: root.reservingOutput(for: owner))
    }

    func analysisInput(_ source: PitchAnalysisRequest, directory: URL) throws -> InferenceInput {
        guard reference.installationID != nil else {
            guard installationID == nil else { throw InferenceFailure.inputIntegrityChanged("Missing installation") }
            return try LegacyAnalysisFolder.input(source)
        }
        guard installationID == nil || installationID?.rawValue == reference.installationID else {
            throw InferenceFailure.inputIntegrityChanged("Changed analysis installation")
        }
        let spec = try installedDeclaration(for: .pitch)
        return try .declared(spec.invocation(for: .pitch, inputs: ["audio": [.analysis(source)]],
                                             parameters: [:], outputDirectory: directory))
    }
}

extension WorkflowModelBinding {
    func imageInput(_ image: ImageRequest, directory: URL) throws -> InferenceInput {
        guard reference.installationID != nil else {
            guard installationID == nil else { throw InferenceFailure.inputIntegrityChanged("Missing installation") }
            return try LegacyImageFolder.input(image)
        }
        let spec = try installedDeclaration(for: .image)
        guard let capability = imageRecipe?.capability else { throw DIssue(code: "workflow.issue.imageRecipeMissing") }
        let profile = try capability.resolvedCapability(for: image).profile
        return try .declared(spec.imageInvocation(image, resolved: profile, directory: directory))
    }

    /// Compare only the original value. Its old output directory is never
    /// reopened; the new job receives the destination of the current session.
    func checkFrozenImage(_ original: InferenceRequest, node: WorkflowNode) throws {
        guard let image = try original.input.frozenImage() else { throw QuickRecipeFailure.incompleteParameters }
        if case .declared(let call) = original.input {
            guard try imageInput(image, directory: call.outputDirectory) == original.input else {
                throw QuickRecipeFailure.incompleteParameters
            }
        }
        let p = node.parameters
        let budget = try WorkflowLanguageMessageForm.memoryBudgetBytes(p)
        guard let recipe = imageRecipe, original.memoryBudgetBytes == budget,
              original.loadingSelection == (p["loadingStrategy"]?.string == "automatic" ? .automatic : nil),
              let prompt = p["promptText"]?.string, let seed = p["seed"]?.string.flatMap(UInt64.init),
              try recipe.request(node: node, prompt: prompt, seed: seed,
                                 references: image.resolvedReferences()) == image else {
            throw QuickRecipeFailure.incompleteParameters
        }
    }
}

extension InferenceInput {
    /// Only the profile-backed image recipe has a portable v1 encoding.
    /// A malformed matching recipe must fail instead of losing its metadata.
    func portableImageRecipe() throws -> ImageRequest? {
        if case .declared(let call) = self, call.parameters["executionProfile"] == nil { return nil }
        return try frozenImage()
    }
}
