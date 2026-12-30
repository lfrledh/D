import DInference
import Foundation
import Observation

/// Ephemeral display event; semantic code and arguments never become run identity.
public struct WorkflowProgressMessage: Equatable, Sendable {
    public let code: String
    public let arguments: [String: String]
    public init(_ code: String, _ arguments: [String: String] = [:]) { self.code = code; self.arguments = arguments }

    init?(completed: Int, total: Int, candidate: (index: Int, count: Int)? = nil) {
        guard total > 0, (0...total).contains(completed) else { return nil }
        var values = ["completed": String(completed), "total": String(total)]
        if let candidate {
            values["index"] = String(candidate.index)
            values["count"] = String(candidate.count)
        }
        self.init(candidate == nil ? "steps" : "candidateProgress", values)
    }

    public var steps: String? {
        guard ["steps", "lowMemorySteps", "candidateProgress"].contains(code),
              let completed = arguments["completed"].flatMap(Int.init),
              let total = arguments["total"].flatMap(Int.init),
              total > 0, (0...total).contains(completed) else { return nil }
        return "\(completed)/\(total)"
    }

    public var isVideoPhase: Bool { ["videoLoading", "videoDecoding", "videoWriting"].contains(code) }

    func applyingMemoryPolicy(_ phase: String) -> Self {
        guard code == "steps" || code == "lowMemorySteps" else { return self }
        return .init(phase == "lowMemoryExecution" ? "lowMemorySteps" : "steps", arguments)
    }
}

public struct WorkflowCallActivity: Equatable, Sendable {
    public let graphID: UUID?
    public let address: WorkflowExecutionAddress?
    public let stepID: UUID
    public let nodeID: UUID
    public let modelIdentity: String?
    public var requestID: UUID?
    public var phase: String
    public var progress: String?
    public var message: WorkflowProgressMessage? = nil
    public var elapsedSeconds: Double
    public var finished: Bool
    public fileprivate(set) var waitingForReleaseID: UUID?
    public fileprivate(set) var reasoning = false
    public fileprivate(set) var candidateIndex: Int?
    public fileprivate(set) var candidateCount: Int?
    public fileprivate(set) var runtimeState: String?
    public fileprivate(set) var batchID: UUID?
    public fileprivate(set) var attemptIndex: Int?

    // Quick submits a single candidate per attempt. Report its place in the
    // frozen batch rather than the service's per-request 1/1 count.
    func quickSnapshot(_ run: QuickRunRecord) -> Self {
        var value = self
        value.batchID = run.batchID
        value.attemptIndex = run.attemptIndex
        if WorkflowModelRoutes.isImage(run.draft.node.operationID), let index = run.attemptIndex {
            value.candidateIndex = index
            value.candidateCount = run.draft.attempts
            if let message, ["generatingCandidate", "candidateProgress"].contains(message.code) {
                var arguments = message.arguments
                arguments["index"] = String(index)
                arguments["count"] = String(run.draft.attempts)
                value.message = .init(message.code, arguments)
            }
        }
        if finished && (run.status == .failed || run.status == .partial) { value.phase = run.status.rawValue }
        return value
    }

    public var stage: String {
        if finished || phase == "cancelling" || phase == "releasing" || phase == "saving" { return phase }
        if waitingForReleaseID != nil { return "waitingForRelease" }
        if let runtimeState, ["releasing", "cancelling"].contains(runtimeState) { return runtimeState }
        if reasoning { return "reasoning" }
        return runtimeState ?? phase
    }
}
/// One service-owned presentation leaf. No checkpoint writes, history revisions,
/// model leases or per-card clocks. Lifetime and clearing follow the service.
@MainActor @Observable public final class WorkflowCallActivityState {
    public private(set) var current: WorkflowCallActivity?
    @ObservationIgnored private var started: TimeInterval?
    @ObservationIgnored private var accumulated: TimeInterval = 0
    @ObservationIgnored private var settled = false
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func admitted(_ timestamp: TimeInterval, requestID: UUID) {
        guard current?.requestID == requestID, current?.finished == false, !settled, started == nil,
              timestamp.isFinite, (0...uptime).contains(timestamp) else { return }
        started = timestamp
        update()
    }
    func settle(requestID: UUID, outcome: RunOutcome) {
        // Short requests can finish between successive runtime snapshots.
        if case .completed(let result) = outcome {
            settle(requestID: requestID, result: result)
        } else if case .failed(.executionBusy) = outcome {
            settle(requestID: requestID, rejected: true)
        } else {
            settle(requestID: requestID)
        }
    }

    /// Freeze the clock at the end of this attempt. Retry approval and
    /// persistence may take arbitrarily long and do not run the engine.
    func settle(requestID: UUID, result: InferenceResult? = nil, rejected: Bool = false) {
        guard current?.requestID == requestID, current?.finished == false, !settled else { return }
        if let raw = result?.metadata["runtime.admittedUptime"], let start = Double(raw) {
            admitted(start, requestID: requestID)
        }
        if !rejected, let started { accumulated += max(0, uptime - started) }
        started = nil
        settled = true
        update()
    }
    func begin(_ context: WorkflowExecutionContext, waitsForAdmission: Bool = false) {
        settled = false
        accumulated = 0
        started = waitsForAdmission ? nil : uptime
        current = .init(graphID: context.graphID, address: context.address, stepID: context.stepID,
            nodeID: context.node.id, modelIdentity: context.node.parameters["modelID"]?.string,
            phase: "preparing", elapsedSeconds: 0, finished: false)
    }
    func beginRequest(_ id: UUID, cancelling: Bool = false) {
        guard var value = current, !value.finished else { return }
        if value.requestID != nil || value.candidateIndex != nil, let started {
            accumulated += max(0, uptime - started)
        }
        started = nil
        settled = false
        value.elapsedSeconds = accumulated
        // A pressure retry can reuse the same ID. Start a fresh display even then.
        value.requestID = id
        value.phase = cancelling ? "cancelling" : "preparing"
        value.waitingForReleaseID = nil
        value.runtimeState = nil
        value.reasoning = false
        if value.message?.code != "generatingCandidate" {
            value.progress = nil
            value.message = nil
        }
        current = value
    }
    func update(requestID: UUID? = nil, phase: String? = nil, progress: String? = nil, message: WorkflowProgressMessage? = nil) {
        if let requestID, current?.requestID != requestID { beginRequest(requestID) }
        guard var value = current, !value.finished else { return }
        if let message, message.code == "generatingCandidate",
           let index = message.arguments["index"].flatMap(Int.init),
           let count = message.arguments["count"].flatMap(Int.init), index > 0, count >= index {
            value.candidateIndex = index
            value.candidateCount = count
            if requestID == nil { value.requestID = nil }
            value.phase = "preparing"
            value.runtimeState = nil
            value.waitingForReleaseID = nil
        }
        if let phase { value.phase = phase }
        if message?.code == "savingResult" { value.phase = "saving" }
        if let progress { value.progress = progress; value.message = message }
        let elapsed = accumulated + (started.map { max(0, uptime - $0) } ?? 0)
        value.elapsedSeconds = (elapsed * 10).rounded(.down) / 10
        if value != current { current = value }
    }
    func observe(_ status: WorkbenchRuntimeStatus, requestID: UUID) {
        if status.activeRunID == requestID, let start = status.admittedUptime {
            admitted(start, requestID: requestID)
        }
        guard var value = current, !value.finished, value.requestID == requestID,
              !["releasing", "cancelling"].contains(value.phase) else { return }
        let queued = status.queuedRunIDs.contains(requestID) && status.activeRunID != requestID
        value.waitingForReleaseID = queued && status.state == .releasing ? status.activeRunID : nil
        if queued { value.runtimeState = "queued" }
        else if status.activeRunID == requestID {
            // Preserve the exact stage even if presentation substitutes a low-memory badge.
            if status.state == .releasing || status.state == .cancelling {
                value.runtimeState = status.state?.rawValue
            } else { value.runtimeState = status.phaseCode ?? status.state?.rawValue }
        } else { value.runtimeState = nil }
        if value != current { current = value }
    }
    func observeReasoning(_ active: Bool, requestID: UUID) {
        guard current?.requestID == requestID, current?.finished == false, current?.reasoning != active else { return }
        current?.reasoning = active
    }
    /// A frozen adopted prefix does not execute again. Retire only its exact
    /// settled waiting call; other calls and in-flight/releasing activity remain.
    func reconcileWaiting(in run: WorkflowRun?) {
        guard let value = current, value.finished, value.phase == "waiting",
              let address = value.address, let run, run.id == address.runID,
              let record = run.planCheckpoint?.records.first(where: {
                  $0.address == address && $0.id == value.stepID && $0.step.node.id == value.nodeID
              }), [.completed, .rejected].contains(record.step.status) else { return }
        current = nil
    }
    func end(phase: String) {
        update(phase: phase, progress: "")
        current?.finished = true
        current?.waitingForReleaseID = nil
        current?.reasoning = false
        current?.runtimeState = nil
        started = nil
    }
}
