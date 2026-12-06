import DInference
import Foundation
import Observation
import Synchronization

/// App-owned decision for the runtime's one active request. It owns no model,
/// queue or execution task and survives workspace/selection changes.
@MainActor @Observable public final class LowMemoryDecisionStore {
    public enum Preference: String, CaseIterable, Sendable { case ask, allow, deny }
    public static let preferenceKey = "D.lowMemoryExecutionPreference.v1"
    public private(set) var preference: Preference
    public private(set) var pending: LowMemoryProposal?
    public private(set) var pendingFiles: ModelFilePreparationProposal?
    public struct PressureRetry: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let request: InferenceRequest
        public let record: InferenceExecutionRecord
        public init(request: InferenceRequest, record: InferenceExecutionRecord) {
            id = UUID(); self.request = request; self.record = record
        }
    }
    public private(set) var pendingPressureRetry: PressureRetry?
    @ObservationIgnored private var pressureTicket: Ticket?
    @ObservationIgnored private var pressureContinuation: CheckedContinuation<Bool, Error>?
    @ObservationIgnored private var fileTicket: Ticket?
    @ObservationIgnored private var fileContinuation: CheckedContinuation<ModelFilePreparationProposal?, Error>?
    public var configureFileLocation: (@MainActor (URL, ModelFilePreparationProposal) async throws -> ModelFilePreparationProposal)?

    @ObservationIgnored private let settings: UserDefaults
    private final class Ticket: Sendable {
        enum State { case pending, decided, cancelled }
        let state = Mutex(State.pending)
        func cancel() { state.withLock { if $0 == .pending { $0 = .cancelled } } }
        func claim() -> Bool { state.withLock { guard $0 == .pending else { return false }; $0 = .decided; return true } }
    }
    @ObservationIgnored private var ticket: Ticket?
    @ObservationIgnored private var continuation: CheckedContinuation<LowMemoryDecision, Error>?

    public init(settings: UserDefaults = .standard) {
        self.settings = settings
        preference = settings.string(forKey: Self.preferenceKey).flatMap(Preference.init(rawValue:)) ?? .ask
    }
    public func setPreference(_ value: Preference) {
        preference = value
        settings.set(value.rawValue, forKey: Self.preferenceKey)
    }
    /// A pressure stop always requires a fresh click, including with saved Allow.
    /// The caller has already drained/released and published any partial content.
    public func decidePressureRetry(_ proposal: PressureRetry) async throws -> Bool {
        try Task.checkCancellation()
        guard pendingPressureRetry == nil, pressureContinuation == nil,
              proposal.record.reason == "pressureStopped", proposal.record.state == .failed,
              proposal.record.requestID == proposal.request.id,
              proposal.request.explicitLowMemoryMethod == nil else {
            throw InferenceFailure.invalidRequest("No matching pressure-stopped request is available for retry.")
        }
        let ticket = Ticket()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { reply in
                guard !Task.isCancelled else { reply.resume(throwing: CancellationError()); return }
                pendingPressureRetry = proposal; pressureTicket = ticket; pressureContinuation = reply
            }
        } onCancel: { [weak self] in
            ticket.cancel()
            Task { @MainActor in self?.cancelPressureRetry(entryToken: proposal.record.submissionID) }
        }
    }
    @discardableResult public func resolvePressureRetry(proposalID: UUID, entryToken: UUID, retry: Bool) -> Bool {
        guard pendingPressureRetry?.id == proposalID,
              pendingPressureRetry?.record.submissionID == entryToken,
              let reply = pressureContinuation else { return false }
        guard pressureTicket?.claim() == true else { cancelPressureRetry(entryToken: entryToken); return false }
        pendingPressureRetry = nil; pressureTicket = nil; pressureContinuation = nil
        reply.resume(returning: retry)
        return true
    }
    public func cancelPressureRetry(entryToken: UUID) {
        guard pendingPressureRetry?.record.submissionID == entryToken, let reply = pressureContinuation else { return }
        pressureTicket?.cancel(); pendingPressureRetry = nil; pressureTicket = nil; pressureContinuation = nil
        reply.resume(throwing: CancellationError())
    }
    public func decide(_ proposal: LowMemoryProposal) async throws -> LowMemoryDecision {
        try Task.checkCancellation()
        switch preference {
        case .allow: return .allowedByPreference
        case .deny: return .denyByPreference
        case .ask: break
        }
        guard pending == nil, continuation == nil else {
            throw InferenceFailure.invalidRequest("A low-memory decision is already pending.")
        }
        let ticket = Ticket()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { reply in
                guard !Task.isCancelled else { reply.resume(throwing: CancellationError()); return }
                pending = proposal
                self.ticket = ticket
                continuation = reply
            }
        } onCancel: { [weak self] in
            ticket.cancel()
            Task { @MainActor in self?.cancel(proposalID: proposal.id, entryToken: proposal.entryToken) }
        }
    }
    public func decideFileCopy(_ proposal: ModelFilePreparationProposal) async throws -> ModelFilePreparationProposal? {
        try Task.checkCancellation()
        guard pendingFiles == nil, fileContinuation == nil else {
            throw InferenceFailure.invalidRequest("A model file-use decision is already pending.")
        }
        let ticket = Ticket()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { reply in
                guard !Task.isCancelled else { reply.resume(throwing: CancellationError()); return }
                pendingFiles = proposal; fileTicket = ticket; fileContinuation = reply
            }
        } onCancel: { [weak self] in
            ticket.cancel()
            Task { @MainActor in self?.cancelFiles(entryToken: proposal.entryToken) }
        }
    }
    public func chooseFileLocation(_ url: URL, proposalID: UUID) async throws {
        guard let proposal = pendingFiles, proposal.id == proposalID, let configureFileLocation else { return }
        let updated = try await configureFileLocation(url, proposal)
        guard pendingFiles?.id == proposalID, updated.entryToken == proposal.entryToken else { return }
        pendingFiles = updated
    }
    @discardableResult public func resolveFiles(proposalID: UUID, entryToken: UUID, copy: Bool) -> Bool {
        guard let proposal = pendingFiles, proposal.id == proposalID, proposal.entryToken == entryToken,
              let reply = fileContinuation else { return false }
        guard !copy || (proposal.destination != nil && (proposal.availableBytes ?? 0) >= proposal.requiredFreeBytes) else { return false }
        guard fileTicket?.claim() == true else { cancelFiles(entryToken: entryToken); return false }
        pendingFiles = nil; fileContinuation = nil; fileTicket = nil
        reply.resume(returning: copy ? proposal : nil)
        return true
    }
    private func cancelFiles(entryToken: UUID) {
        guard pendingFiles?.entryToken == entryToken, let reply = fileContinuation else { return }
        fileTicket?.cancel(); pendingFiles = nil; fileContinuation = nil; fileTicket = nil
        reply.resume(throwing: CancellationError())
    }
    /// Only a deliberate affirmative action can persist allow. Stale UI is inert.
    @discardableResult public func resolve(proposalID: UUID, entryToken: UUID,
                                           allow: Bool, remember: Bool = false) -> Bool {
        guard pending?.id == proposalID, pending?.entryToken == entryToken, let reply = continuation else { return false }
        guard ticket?.claim() == true else {
            cancel(proposalID: proposalID, entryToken: entryToken)
            return false
        }
        pending = nil; continuation = nil; ticket = nil
        if allow && remember { setPreference(.allow) }
        reply.resume(returning: allow ? .allowOnce : .userStopped)
        return true
    }
    private func cancel(proposalID: UUID, entryToken: UUID) {
        guard pending?.id == proposalID, pending?.entryToken == entryToken, let reply = continuation else { return }
        ticket?.cancel()
        pending = nil; continuation = nil; ticket = nil
        reply.resume(throwing: CancellationError())
    }
}

/// Presentation derives from the saved decision; old cancellation diagnostics stay intact.
public enum LowMemoryExecutionPresentation {
    public static func nonExecutionCode(_ records: [InferenceExecutionRecord]?) -> String? {
        guard let record = records?.last else { return nil }
        if record.state == .failed, record.reason == "pressureStopped" { return "memory.pressureStopped" }
        guard record.executionStarted == false else { return nil }
        if record.state == .failed {
            switch record.reason {
            case "noSupportedPlan": return "memory.unsupported"
            case "noSupportedPlanWithinBudget": return "memory.allOverBudget"
            case "fixedOverBudget": return "memory.fixedOverBudget"
            default: return nil
            }
        }
        guard record.state == .stopped else { return nil }
        switch record.decision {
        case .userStopped: return "memory.stopped"
        case .denyByPreference: return "memory.denied"
        default: return nil
        }
    }
}
