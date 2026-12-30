import DInference
import Foundation

public struct WorkbenchRuntimeStatus: Sendable {
    public let activeRunID: UUID?
    public let admittedUptime: TimeInterval?
    public let phase: String?
    public let state: JobState?
    /// D-owned display identity, separate from a backend's original phase text.
    public let phaseCode: String?
    public let queuedRunIDs: [UUID]
    public let lowMemoryMethod: LowMemoryMethod?

    public init(activeRunID: UUID?, phase: String?, queuedRunIDs: [UUID], state: JobState? = nil,
                phaseCode: String? = nil, lowMemoryMethod: LowMemoryMethod? = nil, admittedUptime: TimeInterval? = nil) {
        self.admittedUptime = admittedUptime
        self.activeRunID = activeRunID
        self.phase = phase
        self.state = state
        self.phaseCode = phaseCode
        self.queuedRunIDs = queuedRunIDs
        self.lowMemoryMethod = lowMemoryMethod
    }
}

public extension WorkbenchRuntimeStatus {
    func phaseCode(for runID: UUID) -> String? {
        if activeRunID == runID {
            if state == .cancelling || state == .releasing || state == .saving { return state?.rawValue }
            if let phaseCode, ["awaitingLowMemoryDecision", "cancelling", "releasing", "saving"].contains(phaseCode) {
                return phaseCode
            }
            if lowMemoryMethod != nil { return "lowMemoryExecution" }
            if let phaseCode { return phaseCode }
            return state.map { $0 == .generating ? "running" : $0.rawValue }
        }
        return queuedRunIDs.contains(runID) ? "queued" : nil
    }
    /// A different active request must never label the inspected/queued request.
    func phase(for runID: UUID) -> String? {
        if activeRunID == runID { return phase }
        if queuedRunIDs.contains(runID) { return "Queued / 正在排队" }
        return nil
    }
}
