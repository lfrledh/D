import DInference
import DRuntime
import Foundation

/// Only the editor still speaks in task-specific values. Normalize them before
/// asking the registered engine anything. No secondary admission or compute path.
public struct NativeEngineHost<Implementation: ModelEngine>: DeclaredEngineBackend {
    public private(set) var descriptor: BackendDescriptor
    /// A deployment can share one process implementation across models or
    /// assign separate immutable runtime routes to distinct installed recipes.
    package enum Deployment {
        case shared
        case dedicated(id: String, revision: String)
    }
    package let implementation: Implementation
    private var registration: RegisteredEngine
    private let commandRegistration: @Sendable (EngineDeclaration, ModelReference) throws -> RegisteredEngine

    private let projectInput: @Sendable (InferenceRequest, String?) throws -> InferenceRequest
    private var commandScope: (model: ModelReference, id: String)?

    private func bind(_ request: InferenceRequest) throws -> InferenceRequest {
        if let scope = commandScope {
            guard scope.model == request.model, case .declared(let call) = request.input,
                  call.modelID == scope.id else {
                throw InferenceFailure.inputIntegrityChanged("Command scope changed")
            }
        }
        return try projectInput(request, commandScope?.id)
    }
    public let declarations: [EngineDeclaration]

    package static func catalog(id: String, mode: EngineRegistration.Mode = .native) throws -> (EngineRegistration, [EngineDeclaration]) {
        let catalog = try SignedEngineIndex.catalog.get()
        guard let row = catalog.engines.first(where: { $0.id == id && $0.mode == mode }) else {
            throw InferenceFailure.unknownBackend(id)
        }
        return (row, catalog.models.filter { $0.engine.id == id })
    }

    package init(implementation: Implementation, id: String, directory: URL, mode: EngineRegistration.Mode = .native,
         deployment: Deployment = .shared,
         defaultBudget: UInt64 = ResourceBudgetPolicy().inferenceBudgetBytes(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory),
         project: @escaping @Sendable (InferenceRequest, [EngineDeclaration]) throws -> EngineInvocation) throws {
        let (engine, available) = try Self.catalog(id: id, mode: mode)
        let models: [EngineDeclaration]
        let route: String
        switch deployment {
        case .shared: models = available; route = id
        case let .dedicated(key, revision):
            models = available.filter { $0.executionRevision == revision }
            guard !key.isEmpty, models.count == 1 else { throw InferenceFailure.unknownBackend(key) }
            route = key
        }
        declarations = models
        self.implementation = implementation
        // The build checks these keys against both language bundles. The backend
        // itself deliberately does not link UI or load a user's language pack.
        let keys = SignedEngineIndex.registrationKeys(for: models)
        commandRegistration = { spec, reference in
            try RegisteredEngine(id: id, implementationVersion: engine.implementationVersion,
                versions: [id: engine.version], engine: implementation,
                models: [spec], languageKeys: keys, standalone: reference) { request in
                    guard case .declared(let call) = request.input, call.modelID == spec.id,
                          call.outputDirectory.absoluteURL == directory.absoluteURL else {
                        throw InferenceFailure.inputIntegrityChanged("Changed command workspace")
                    }
                    return (directory, .folder(reference.directory))
                }
        }
        registration = try RegisteredEngine(id: id, implementationVersion: engine.implementationVersion,
            versions: [id: engine.version], engine: implementation,
            models: models, languageKeys: keys) { request in
                guard request.model.directory.isFileURL, request.model.directory.path.hasPrefix("/") else {
                    throw InferenceFailure.inputIntegrityChanged("Invalid execution scope")
                }
                guard case .declared(let call) = request.input else {
                    throw InferenceFailure.invalidRequest("Missing invocation")
                }
                if try call.reservedTaskName(under: directory, owner: request.id) != nil,
                   request.model.installationID == nil {
                    throw InferenceFailure.inputIntegrityChanged("Missing workspace owner")
                }
                return (call.outputDirectory, request.model.installationID == nil ? .folder(request.model.directory) : .installation)
            }
        descriptor = .init(id: route, version: registration.descriptor.version,
                           capabilities: registration.descriptor.capabilities)
        projectInput = { request, commandID in
            try request.validate()
            let call: EngineInvocation
            if case .declared(let frozen) = request.input {
                guard request.model.revision != nil,
                      request.model.installationID != nil || commandID == frozen.modelID else {
                    throw InferenceFailure.inputIntegrityChanged("Missing installed model")
                }
                if frozen.task.resultMediaType == nil {
                    // A text result travels in memory. Never pass the caller's path to the engine.
                    call = try frozen.withTextWorkspace(directory)
                } else {
                    _ = try frozen.reservedTaskName(under: directory, owner: request.id)
                    call = frozen
                }
            } else {
                call = try project(request, models)
            }
            guard let spec = models.first(where: { $0.id == call.modelID && (commandID == $0.id ? $0.allowsCommand : $0.offered) }),
                  request.model.revision == nil || request.model.revision == spec.executionRevision,
                  call.method == request.explicitLowMemoryMethod, call.task.capability == request.input.capability else {
                throw InferenceFailure.inputIntegrityChanged("Frozen execution binding changed")
            }
            // Standalone CLI and pre-installation inspection have no durable ID.
            // Scope those references to this call only. Never persist that scope,
            // replace an existing installation, or obtain access to another URL.
            let scoped = ModelReference(directory: request.model.directory, revision: spec.executionRevision,
                                        installationID: request.model.installationID)
            let budget = request.memoryBudgetBytes ?? defaultBudget
            return try InferenceRequest.freeze(id: request.id, model: scoped, input: .declared(call),
                memoryBudgetBytes: budget, priority: request.priority, loadingSelection: request.loadingSelection)
        }
    }

    package func projected(_ request: InferenceRequest) throws -> InferenceRequest { try bind(request) }

    public func inspectForRegistration(_ request: InferenceRequest) async throws -> ResourceEstimate {
        try await registration.inspectForRegistration(bind(request))
    }

    public func estimate(_ request: InferenceRequest) async throws -> ResourceEstimate {
        try await registration.estimate(bind(request))
    }
    public func lowMemoryPlans(for request: InferenceRequest) async throws -> [InferenceExecutionPlan] {
        try await registration.lowMemoryPlans(for: bind(request)).map { plan in
            let original = try request.lowMemoryRequest(method: plan.method)
            guard try bind(original) == plan.request else {
                throw InferenceFailure.inputIntegrityChanged("Residency changed the projection")
            }
            return .init(request: original, method: plan.method, strategyVersion: plan.strategyVersion,
                         modelIdentityToken: plan.modelIdentityToken)
        }
    }
    private func bound(_ plan: InferenceExecutionPlan, _ original: InferenceRequest) throws -> InferenceExecutionPlan {
        try plan.validateSemantics(original: original)
        return .init(request: try bind(plan.request), method: plan.method, strategyVersion: plan.strategyVersion,
                     modelIdentityToken: plan.modelIdentityToken)
    }
    public func validate(_ plan: InferenceExecutionPlan, for original: InferenceRequest) async throws {
        try await registration.validate(bound(plan, original), for: bind(original))
    }
    public func execute(_ plan: InferenceExecutionPlan, for original: InferenceRequest,
                        emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try await registration.execute(bound(plan, original), for: bind(original), emit: emit)
    }
    public func execute(_ request: InferenceRequest, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try await registration.execute(bind(request), emit: emit)
    }
    public func release() async { await registration.release() }
}

extension NativeEngineHost: CommandBackend {
    package func scoped(to directory: URL, declaration: EngineDeclaration) throws -> any InferenceBackend {
        guard commandScope == nil, directory.isFileURL, directory.path.hasPrefix("/"),
              declaration.allowsCommand, declarations.contains(declaration) else {
            throw InferenceFailure.invalidRequest("Unregistered command model")
        }
        var copy = self
        let reference = ModelReference(directory: directory, revision: declaration.executionRevision)
        copy.commandScope = (reference, declaration.id)
        copy.registration = try commandRegistration(declaration, reference)
        copy.descriptor = .init(id: descriptor.id, version: descriptor.version,
                                capabilities: copy.registration.descriptor.capabilities)
        return copy
    }
}

extension SignedEngineIndex {
    package static func registrationKeys(for declarations: [EngineDeclaration]) -> Set<String> {
        var keys: Set<String> = []
        for spec in declarations {
            let display = spec.display
            keys.formUnion([display.purposeKey, display.precisionKey, display.deviceKey].compactMap { $0 })
            for item in display.specifications ?? [] { keys.formUnion(item.languageKeys) }
            for task in spec.tasks { keys.formUnion(task.parameters.map(\.helpKey)) }
            guard let origin = spec.acquisitionDisclosure else { continue }
            keys.insert(origin.summaryKey)
            for component in origin.components {
                keys.insert(component.summaryKey)
                keys.formUnion(component.scopes.map { "modelAcquisition.scope." + $0 })
                keys.formUnion(component.sources.map { "modelAcquisition.evidence." + $0.evidence })
            }
        }
        return keys
    }
}
