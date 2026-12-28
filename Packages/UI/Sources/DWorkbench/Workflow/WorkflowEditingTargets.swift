import Foundation

public struct WorkflowAssetBindingTarget: Sendable, Equatable {
    public let instanceID: UUID
    public let graphID: UUID
    public let revision: UUID
    public let path: [WorkflowBodyLocation]
    public let node: WorkflowNode
}

public struct WorkflowCanvasInsertionTarget: Sendable, Equatable {
    public let projectID: UUID
    public let instanceID: UUID
    public let rootID: UUID?
    public let revision: UUID
    public let bodyID: UUID?
    public let path: [WorkflowBodyLocation]
}

/// Display evidence only; execution admission continues to validate independently.
public enum WorkflowOutputComparison: Equatable, Sendable {
    case matching, changed, missingUpstream
    case unavailable(String)
    public var stale: Bool { self != .matching }
}

public struct WorkflowNodePresentationStatus: Equatable, Sendable {
    public let status: WorkflowStepStatus
    public let comparison: WorkflowOutputComparison
    public var stale: Bool { comparison.stale }
}
