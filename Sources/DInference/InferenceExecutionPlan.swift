import Foundation

/// Only residency changes. The backend still establishes exact variant support.
public enum LowMemoryMethod: String, Codable, Sendable { case layered, streaming }

public struct InferenceExecutionPlan: Codable, Sendable, Equatable {
    public let request: InferenceRequest
    public let method: LowMemoryMethod
    public let strategyVersion: Int
    /// A seal of the admitted files, not a replacement for content verification.
    public let modelIdentityToken: String
    public init(request: InferenceRequest, method: LowMemoryMethod, strategyVersion: Int,
                modelIdentityToken: String) {
        self.request = request; self.method = method; self.strategyVersion = strategyVersion
        self.modelIdentityToken = modelIdentityToken
    }

    public func validateSemantics(original: InferenceRequest) throws {
        guard strategyVersion > 0, !modelIdentityToken.isEmpty,
              request == (try original.lowMemoryRequest(method: method)) else {
            throw InferenceFailure.invalidRequest("The execution plan changed protected request values.")
        }
    }
}

public extension InferenceRequest {
    /// Value copies retain every semantic field, including fields added in future.
    /// This helper grants no permission and does not assert backend support.
    func lowMemoryRequest(method: LowMemoryMethod) throws -> Self {
        let changed: InferenceInput
        if case .declared(let call) = input {
            changed = .declared(call.selecting(method))
        } else {
            changed = try input.selectingLegacy(method)
        }
        return try Self.freeze(id: id, model: model, input: changed, memoryBudgetBytes: memoryBudgetBytes,
                               priority: priority, loadingSelection: nil)
    }

    var explicitLowMemoryMethod: LowMemoryMethod? { frozenLoading.method }

    fileprivate var frozenLoading: (method: LowMemoryMethod?, recorded: String) {
        if case .declared(let invocation) = input {
            return (invocation.method, invocation.method?.rawValue ?? "resident")
        }
        return input.legacyLoading
    }
}

/// Optional, bounded extension. Existing backends keep their fixed behavior.
public protocol InferenceExecutionPlanning: InferenceBackend {
    func lowMemoryPlans(for request: InferenceRequest) async throws -> [InferenceExecutionPlan]
    func validate(_ plan: InferenceExecutionPlan, for original: InferenceRequest) async throws
    /// Must carry the approved file seal into loading, not recapture it as a new baseline.
    func execute(_ plan: InferenceExecutionPlan, for original: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult
}

public struct LowMemoryProposal: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let entryToken: UUID
    public let original: InferenceRequest
    public let backend: BackendDescriptor
    public let plan: InferenceExecutionPlan
    public let preferredEstimate: ResourceEstimate
    public let estimate: ResourceEstimate
    public let budget: UInt64
    public init(id: UUID = UUID(), entryToken: UUID, original: InferenceRequest,
                backend: BackendDescriptor, plan: InferenceExecutionPlan,
                preferredEstimate: ResourceEstimate, estimate: ResourceEstimate, budget: UInt64) {
        self.id = id; self.entryToken = entryToken; self.original = original; self.backend = backend
        self.plan = plan; self.preferredEstimate = preferredEstimate; self.estimate = estimate; self.budget = budget
    }
}

public enum LowMemoryDecision: String, Codable, Sendable {
    case allowOnce, allowedByPreference, denyByPreference, userStopped
    public var permitsExecution: Bool { self == .allowOnce || self == .allowedByPreference }
}

/// One small record retained by the existing run handle, including failures/cancellation.
public struct InferenceExecutionRecord: Sendable, Codable, Equatable {
    public struct Candidate: Sendable, Codable, Equatable {
        public let method: LowMemoryMethod
        public let strategyVersion: Int
        public let estimate: ResourceEstimate
        public let withinBudget: Bool
        public init(plan: InferenceExecutionPlan, estimate: ResourceEstimate, budget: UInt64) {
            method = plan.method; strategyVersion = plan.strategyVersion
            self.estimate = estimate; withinBudget = estimate.peakBytes <= budget
        }
    }
    public enum State: String, Codable, Sendable {
        case evaluating, awaitingDecision, selected, stopped, completed, failed, cancelled
    }
    public var state: State
    public let requestID: UUID
    /// Distinguishes explicit retries that retain the same logical request/call ID.
    public let submissionID: UUID
    public let requested: InferenceLoadingSelection?
    public let preferredMode: String
    public let backend: BackendDescriptor
    public private(set) var model: ModelReference
    /// Original frozen model stays above; an explicitly prepared execution copy is separate.
    public var executionModel: ModelReference?
    public var preparationIdentity: String?
    public var executionModelIdentityToken: String?
    public let budget: UInt64
    public var preferredEstimate: ResourceEstimate?
    public var lowMemoryEstimate: ResourceEstimate?
    public var method: LowMemoryMethod?
    public var strategyVersion: Int?
    public var modelIdentityToken: String?
    public var decision: LowMemoryDecision?
    public var explicitlySelected: Bool
    public var reason: String?
    public var failureDiagnostic: String?
    public var candidates: [Candidate] = []
    public var measurements: [String: String]?
    /// True only after admission and immediately before the backend call. Old records stay unknown.
    public var executionStarted: Bool?
    public init(request: InferenceRequest, backend: BackendDescriptor, budget: UInt64, submissionID: UUID = UUID()) {
        state = .evaluating; executionStarted = false; requestID = request.id; self.submissionID = submissionID; requested = request.loadingSelection; self.backend = backend
        model = request.model; self.budget = budget
        let mode = request.frozenLoading
        preferredMode = mode.recorded
        method = mode.method
        explicitlySelected = mode.method != nil
    }

    /// The application may resolve a previously consented copy before backend
    /// admission. Keep the frozen source while attributing the checked seal to
    /// the actual files; an inaccessible original is not retrospectively sealed.
    public func retainingSource(_ source: ModelReference, execution: ModelReference,
                                preparation: String?) -> Self {
        guard model == execution, source != execution else { return self }
        var value = self
        value.model = source
        if value.executionModel == nil {
            value.executionModel = execution
            value.executionModelIdentityToken = value.modelIdentityToken
        }
        value.modelIdentityToken = nil
        value.preparationIdentity = value.preparationIdentity ?? preparation
        return value
    }
}

public extension Array where Element == InferenceExecutionRecord {
    /// A saved call keeps prior submissions; a repeated save updates only its own record.
    func mergingExecutionRecords(_ incoming: [Element]) -> [Element] {
        var result = self
        for record in incoming {
            if let index = result.firstIndex(where: { $0.submissionID == record.submissionID }) { result[index] = record }
            else { result.append(record) }
        }
        return result
    }
}

/// Bridge for pre-declaration requests. Only the execution copy changes;
/// stored preferences and historical labels must round-trip unchanged.
private extension InferenceInput {
    func selectingLegacy(_ method: LowMemoryMethod) throws -> Self {
        let changed: Self
        switch (self, method) {
        case (.text(var value), .layered):
            value.loadingStrategy = .ssdLayered; changed = .text(value)
        case (.image(var value), .layered):
            value.loadingStrategy = .ssdLayered; changed = .image(value)
        case (.audio(var value), .layered):
            if var ace = value.ace {
                ace.loadingStrategy = .ssdLayered
                value.parameters = .aceStep15(ace)
            } else if var diffusion = value.diffusion {
                diffusion.loadingStrategy = .ssdLayered
                value.parameters = .diffusion(diffusion)
            } else { throw InferenceFailure.invalidRequest("This audio operation has no layered strategy.") }
            changed = .audio(value)
        case (.video(var value), .streaming):
            switch value.adapterOptions {
            case .wan: value.adapterOptions = .wan(streamWeights: true)
            case .h3: value.adapterOptions = .h3(streamWeights: true)
            case .ltx(_, let guidance):
                value.adapterOptions = .ltx(streamWeights: true, spatiotemporalGuidance: guidance)
            case nil:
                guard value.executionProfile == VideoExecutionCapability.wan21.profile else {
                    throw InferenceFailure.invalidRequest("This video request has no streaming strategy.")
                }
                value.adapterOptions = .wan(streamWeights: true)
            }
            changed = .video(value)
        default: throw InferenceFailure.invalidRequest("Unsupported execution organization.")
        }
        return changed
    }

    var legacyLoading: (method: LowMemoryMethod?, recorded: String) {
        switch self {
        case .text(let v):
            return (v.loadingStrategy == .ssdLayered ? .layered : nil, v.loadingStrategy?.rawValue ?? "resident")
        case .image(let v):
            return (v.loadingStrategy == .ssdLayered ? .layered : nil, v.loadingStrategy?.rawValue ?? "staged")
        case .audio(let v):
            let layered = v.ace?.loadingStrategy == .ssdLayered || v.diffusion?.loadingStrategy == .ssdLayered
            return (layered ? .layered : nil, v.ace?.loadingStrategy.rawValue ?? v.diffusion?.loadingStrategy?.rawValue ?? "resident")
        case .video(let v):
            switch v.adapterOptions {
            case .wan(true), .h3(true), .ltx(true, _): return (.streaming, "streaming")
            default: return (nil, "resident")
            }
        default: return (nil, "resident")
        }
    }
}
