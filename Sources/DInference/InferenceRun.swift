import Foundation

public enum InferenceFailure: Error, Sendable, Codable, Equatable, LocalizedError {
    case invalidRequest(String, presentationCode: String? = nil, arguments: [String: String]? = nil)
    case unknownBackend(String)
    case unsupportedCapability(InferenceCapability)
    case duplicateRun
    case queueFull
    case runtimeClosed
    case invalidResourceEstimate
    case lowMemoryDecisionRequired
    /// Cooperative pressure stop, resolved only after execution drains and releases.
    case memoryPressureStopped
    case memoryBudgetExceeded(required: UInt64, limit: UInt64)
    case consumerTooSlow
    case backendFailed(String)
    /// Verified input modification is a protection failure even when the caller
    /// also cancelled. Backends must retain the original stop/error context.
    case inputIntegrityChanged(String)
    /// Required cleanup could not be confirmed; runtime closes admission, including
    /// queued work. A still-running process must retain its lease; a drained backend
    /// releases compute ownership while preserving unconfirmed files for diagnosis.
    case resourceCleanupUnconfirmed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let reason, _, _): reason
        case .unknownBackend(let id): "Unknown inference backend: \(id)"
        case .unsupportedCapability(let capability): "Unsupported capability: \(capability.rawValue)"
        case .duplicateRun: "This run ID is already active or queued."
        case .queueFull: "The inference queue is full."
        case .runtimeClosed: "The inference runtime has been shut down."
        case .invalidResourceEstimate: "The backend did not provide a positive memory estimate."
        case .lowMemoryDecisionRequired: "This request needs a low-memory execution decision."
        case .memoryPressureStopped: "System memory pressure stopped this run."
        case .memoryBudgetExceeded(let required, let limit): "Estimated memory \(required) exceeds budget \(limit)."
        case .consumerTooSlow: "Output buffer is full; inference stopped to avoid silently losing output."
        case .backendFailed(let reason): reason
        case .inputIntegrityChanged(let reason): reason
        case .resourceCleanupUnconfirmed(let reason): reason
        }
    }
}

public enum RunOutcome: Sendable, Equatable {
    case completed(InferenceResult)
    case cancelled
    case failed(InferenceFailure)
}

/// Single-consumer output stream. Runtime production awaits bounded capacity without losing deltas.
/// Consume events while awaiting completion; an unconsumed full stream pauses production.
/// Backend errors follow the already accepted prefix. Historical overflow failures remain decodable.
/// outcome() is authoritative: it resolves only after backend cleanup, even on cancellation.
/// Call cancel() when abandoning a run; merely retaining an unconsumed handle does not cancel it.
public struct InferenceRun: Sendable {
    public let id: UUID
    public let events: InferenceEvents
    private let cancelOperation: @Sendable () async -> Void
    private let outcomeOperation: @Sendable () async -> RunOutcome
    private let executionRecordOperation: @Sendable () async -> InferenceExecutionRecord?

    public init(id: UUID, events: AsyncThrowingStream<InferenceOutput, Error>,
                cancel: @escaping @Sendable () async -> Void,
                outcome: @escaping @Sendable () async -> RunOutcome,
                executionRecord: @escaping @Sendable () async -> InferenceExecutionRecord? = { nil }) {
        self.id = id
        self.events = InferenceEvents(stream: events, cancel: cancel)
        self.cancelOperation = cancel
        self.outcomeOperation = outcome
        self.executionRecordOperation = executionRecord
    }

    /// Pull-based delivery lets the runtime await bounded capacity without an extra stream buffer.
    public init(id: UUID, nextEvent: @escaping @Sendable () async throws -> InferenceOutput?,
                cancel: @escaping @Sendable () async -> Void,
                outcome: @escaping @Sendable () async -> RunOutcome,
                executionRecord: @escaping @Sendable () async -> InferenceExecutionRecord? = { nil }) {
        self.id = id
        self.events = InferenceEvents(pull: nextEvent, cancel: cancel)
        self.cancelOperation = cancel
        self.outcomeOperation = outcome
        self.executionRecordOperation = executionRecord
    }

    public func cancel() async { await cancelOperation() }
    public func outcome() async -> RunOutcome { await outcomeOperation() }
    public func executionRecord() async -> InferenceExecutionRecord? { await executionRecordOperation() }
}

/// The same entry point can be used by a workbench, headless caller, or future assistant harness.
public protocol InferenceEngine: Sendable {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun
}
