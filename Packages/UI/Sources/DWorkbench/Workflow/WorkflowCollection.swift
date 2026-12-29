import Foundation

public enum WorkflowCollection {
    public struct CollectionTarget: Equatable, Sendable, Codable {
        public let operationID: UUID
        public let instanceID: UUID
        public let name: String
        public let sourceInstanceID: UUID
        public let source: WorkflowAssetReference
        public let sourceRunID: UUID?
        public init(instanceID: UUID, name: String, sourceInstanceID: UUID, source: WorkflowAssetReference,
                    sourceRunID: UUID? = nil) {
            operationID = UUID()
            self.sourceRunID = sourceRunID
            self.instanceID = instanceID; self.name = name
            self.sourceInstanceID = sourceInstanceID; self.source = source
        }
    }
    public enum CollectionReceipt: Sendable {
        case saved(CollectionTarget, destination: WorkflowAssetReference, reused: Bool)
        case cancelled(CollectionTarget)
        case failed(CollectionTarget, DIssue, copyRetained: Bool = false)
    }
}
