import Foundation

public struct WorkflowToolReference: Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var version: Int
    public var digest: String
    public init(id: UUID, version: Int, digest: String) { self.id = id; self.version = version; self.digest = digest }
}

public enum WorkflowAddressComponent: Codable, Sendable, Equatable, Hashable {
    case node(UUID), branch(Bool), item(String), iteration(Int), tool(WorkflowToolReference)
}
public struct WorkflowExecutionAddress: Codable, Sendable, Equatable, Hashable {
    public var runID: UUID
    public var path: [WorkflowAddressComponent]
    public init(runID: UUID, path: [WorkflowAddressComponent] = []) { self.runID = runID; self.path = path }
    public func appending(_ component: WorkflowAddressComponent) -> Self { .init(runID: runID, path: path + [component]) }
}

public struct WorkflowCallReference: Codable, Sendable, Equatable {
    public var address: WorkflowExecutionAddress
    public var stepID: UUID

    public init(address: WorkflowExecutionAddress, stepID: UUID) {
        self.address = address
        self.stepID = stepID
    }
}
