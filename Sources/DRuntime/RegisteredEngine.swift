import DInference
import Foundation

/// The scheduler must bind its own budget even while the editor still sends typed inputs.
public protocol DeclaredEngineBackend: InferenceExecutionPlanning {}

public extension EngineInvocation {
    /// A host can allocate the task directory itself, or the workbench may
    /// reserve its exact name. Never interpret a caller's arbitrary path.
    func reservedTaskName(under root: URL, owner: UUID) throws -> String? {
        if outputDirectory.absoluteURL == root.absoluteURL { return nil }
        let name = outputDirectory.lastPathComponent
        guard task.resultMediaType != nil, name.utf8.count == 73,
              name.lowercased().hasPrefix(owner.uuidString.lowercased() + "-"),
              UUID(uuidString: String(name.suffix(36))) != nil,
              outputDirectory.absoluteURL == root.appendingPathComponent(name, isDirectory: true).absoluteURL
        else { throw InferenceFailure.inputIntegrityChanged("Changed workspace") }
        return name
    }
}

/// One adapter per engine in the existing scheduler. Only application assembly supplies
/// the engine instance. Neither a saved request nor a model directory can register code.
public actor RegisteredEngine: DeclaredEngineBackend {
    public nonisolated let descriptor: BackendDescriptor
    private let standalone: ModelReference?
    private let declarations: [String: EngineDeclaration]
    private let engine: any ModelEngine
    /// Supplied by the application, not the archive. Recheck the live installation,
    /// input grants and output workspace at each boundary, including after a prompt.
    private let authorize: @Sendable (InferenceRequest) async throws -> (URL, EngineAccess)
    private struct Admission {
        let job: EngineJob
        let spec: EngineDeclaration
        let choices: [EngineEstimate]
        let inspection: EngineInspection
        var approval: String
    }
    private var admission: Admission?

    public init(id: String, implementationVersion: String? = nil, versions: [String: Int], engine: any ModelEngine,
                models: [EngineDeclaration], languageKeys: Set<String>, standalone: ModelReference? = nil,
                authorize: @escaping @Sendable (InferenceRequest) async throws -> (URL, EngineAccess)) throws {
        if let reference = standalone {
            guard models.count == 1, let spec = models.first, spec.allowsCommand,
                  reference.revision == spec.executionRevision, reference.installationID == nil,
                  EngineAccess.folder(reference.directory).permits(reference) else {
                throw InferenceFailure.invalidRequest("Invalid command binding")
            }
        }
        self.standalone = standalone
        self.authorize = authorize
        guard let version = versions[id], version > 0, !models.isEmpty else {
            throw InferenceFailure.unknownBackend(id)
        }
        var index = [String: EngineDeclaration]()
        for spec in models {
            try spec.validate(engines: versions, keys: languageKeys)
            guard spec.engine.id == id, index.updateValue(spec, forKey: spec.id) == nil else {
                throw InferenceFailure.invalidRequest("Inconsistent model registration")
            }
        }
        self.engine = engine
        declarations = index
        descriptor = .init(id: id, version: implementationVersion ?? String(version),
                           capabilities: Set(models.filter { standalone == nil ? $0.offered : $0.allowsCommand }.flatMap { $0.tasks.map { $0.task.capability } }))
    }

    private func inspect(_ request: InferenceRequest) async throws -> (EngineDeclaration, EngineInspection, EngineJob) {
        guard case .declared(let call) = request.input, let spec = declarations[call.modelID],
              (standalone == nil ? spec.offered : standalone == request.model && spec.allowsCommand),
              request.model.revision == spec.executionRevision else {
            throw InferenceFailure.invalidRequest("Unknown model binding")
        }
        try Task.checkCancellation()
        let (output, access) = try await authorize(request)
        guard access.permits(request.model), output.absoluteURL == call.outputDirectory.absoluteURL else {
            throw InferenceFailure.inputIntegrityChanged("Output workspace changed")
        }
        try Task.checkCancellation()
        let inspection = try await engine.inspect(request.model, residency: call.residency, declaration: spec)
        try Task.checkCancellation()
        let job = try EngineJob(request: request, declaration: spec, seal: inspection.seal, access: access,
                                componentSeal: inspection.componentSeal)
        return (spec, inspection, job)
    }

    private static func matchesInstallation(_ approved: Admission, _ next: EngineJob) -> Bool {
        guard approved.job.seal == next.seal else { return false }
        if approved.job.componentSeal == next.componentSeal { return true }
        // Only a missing component can be attached. Replacing or removing one
        // that was already bound must invalidate approval, even at equal size.
        return approved.inspection.needsCopy && approved.job.componentSeal == nil && next.componentSeal != nil
    }

    public func estimate(_ request: InferenceRequest) async throws -> ResourceEstimate {
        let (assessed, resources) = try await assessment(request)
        var next = assessed
        if let prior = admission, prior.job.model == next.job.model,
           !Self.matchesInstallation(prior, next.job) {
            throw InferenceFailure.inputIntegrityChanged("The installation changed during admission.")
        }
        // Keep the original decision only for this admission. The newly
        // generated component is pinned independently in next.job. A retry
        // after release must compare every formerly present component.
        if let prior = admission, prior.job.model == next.job.model, prior.job.id == next.job.id {
            next.approval = prior.approval
        }
        admission = next
        return resources
    }

    /// Registration is independent of the execution slot, including an outstanding prompt.
    public func inspectForRegistration(_ request: InferenceRequest) async throws -> ResourceEstimate {
        try await assessment(request).1
    }

    private func assessment(_ request: InferenceRequest) async throws -> (Admission, ResourceEstimate) {
        let (spec, inspection, job) = try await inspect(request)
        let choices = try await engine.estimate(job, declaration: spec)
        guard Set(choices.map(\.method)).count == choices.count,
              Set(choices.map { $0.method == nil ? EngineResidency.full : .low }) == Set(spec.residency),
              choices.allSatisfy({ $0.version > 0 && $0.resources.peakBytes > 0 }),
              let preferred = choices.first(where: { $0.method == job.invocation.method }) else {
            throw InferenceFailure.invalidResourceEstimate
        }
        try Task.checkCancellation()
        let identity = job.componentSeal.map { "bound:\(job.seal.utf8.count):\(job.seal)\($0)" } ?? job.seal
        return (Admission(job: job, spec: spec, choices: choices, inspection: inspection,
                          approval: identity), preferred.resources)
    }

    public func lowMemoryPlans(for request: InferenceRequest) async throws -> [InferenceExecutionPlan] {
        if admission?.job.model != request.model { _ = try await estimate(request) }
        guard let prior = admission, prior.job == (try await inspect(request)).2
        else { throw InferenceFailure.invalidRequest("Unmatched admission") }
        return try prior.choices.compactMap { choice in
            guard let method = choice.method else { return nil }
            return InferenceExecutionPlan(request: try request.lowMemoryRequest(method: method),
                                          method: method, strategyVersion: choice.version,
                                          modelIdentityToken: prior.approval)
        }
    }

    public func validate(_ plan: InferenceExecutionPlan, for original: InferenceRequest) async throws {
        try plan.validateSemantics(original: original)
        let (_, _, job) = try await inspect(plan.request)
        guard let prior = admission, prior.job.id == job.id, prior.job.model == job.model,
              Self.matchesInstallation(prior, job), prior.approval == plan.modelIdentityToken,
              prior.choices.contains(where: { $0.method == plan.method && $0.version == plan.strategyVersion })
        else { throw InferenceFailure.inputIntegrityChanged("The approved model or plan changed.") }
    }

    public func execute(_ plan: InferenceExecutionPlan, for original: InferenceRequest,
                        emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try await validate(plan, for: original)
        return try await execute(plan.request, emit: emit)
    }

    public func execute(_ request: InferenceRequest, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        // A direct (non-scheduler) caller must still pass the same checks.
        if admission == nil { _ = try await estimate(request) }
        let (spec, inspection, job) = try await inspect(request)
        guard let prior = admission, prior.job == job, prior.inspection == inspection,
              !inspection.needsCopy,
              let selected = prior.choices.first(where: { $0.method == job.invocation.method }),
              selected.resources.peakBytes <= job.memoryBudgetBytes else {
            throw InferenceFailure.inputIntegrityChanged("No matching ready installation and budget")
        }
        try Task.checkCancellation()
        let result = try await engine.run(job, declaration: spec) { event in
            try EngineJob.validate(event, running: job)
            try await emit(event)
        }
        try job.validate(result)
        return result
    }

    public func release() async {
        await engine.release()
        admission = nil
    }
}
