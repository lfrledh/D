import Foundation

public enum WorkflowDataKind: String, Codable, Sendable, CaseIterable { case text, image, images, receipt, number, boolean, enumeration, record, list, optional, result, audio, video, notes, chords, tempo, pitch, document, vector }
public enum WorkflowScalar: Codable, Sendable, Equatable {
    case text(String), integer(Int), decimal(Double), flag(Bool)
    public var string: String? { if case .text(let v) = self { v } else { nil } }
    public var integer: Int? { if case .integer(let v) = self { v } else { nil } }
    public var decimal: Double? { if case .decimal(let v) = self { v } else { nil } }
    public var flag: Bool? { if case .flag(let v) = self { v } else { nil } }
}

/// Immutable published content; locations remain owned and resolved by ProjectStore.
public struct WorkflowAssetReference: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: UUID { assetID }
    public let projectID: UUID
    public let assetID: UUID
    public let version: UUID
    public let kind: WorkflowDataKind
    public let sha256: String
    public init(projectID: UUID, assetID: UUID, version: UUID = UUID(), kind: WorkflowDataKind, sha256: String) {
        self.projectID = projectID; self.assetID = assetID; self.version = version; self.kind = kind; self.sha256 = sha256
    }
}

public struct WorkflowCandidate: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let attemptID: UUID
    public var asset: WorkflowAssetReference?
    public var error: String? { didSet { errorCode = nil; errorArguments = nil } }
    public var errorCode: String?
    public var errorArguments: [String: String]?
    public let seed: String
    public init(id: UUID = UUID(), attemptID: UUID = UUID(), asset: WorkflowAssetReference? = nil,
                error: String? = nil, seed: String, errorCode: String? = nil, errorArguments: [String: String]? = nil) {
        self.id = id; self.attemptID = attemptID; self.asset = asset; self.error = error; self.seed = seed; self.errorCode = errorCode; self.errorArguments = errorArguments
    }
}
public struct WorkflowExportReceipt: Codable, Sendable, Equatable {
    public let id: UUID
    public let names: [String]
    public let hashes: [String]
    public let completedAt: Date
    public init(id: UUID, names: [String], hashes: [String], completedAt: Date = Date()) {
        self.id = id; self.names = names; self.hashes = hashes; self.completedAt = completedAt
    }
}
public struct WorkflowConnection: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourceNode: UUID
    public var sourcePort: String
    public var targetNode: UUID
    public var targetPort: String
    public init(id: UUID = UUID(), sourceNode: UUID, sourcePort: String = "output", targetNode: UUID, targetPort: String = "input") {
        self.id = id; self.sourceNode = sourceNode; self.sourcePort = sourcePort; self.targetNode = targetNode; self.targetPort = targetPort
    }
}
public struct WorkflowSnapshotPointer: Codable, Sendable, Equatable {
    public let generation: UUID
    public let byteCount: Int
    public let sha256: String
    public var relativePath: String { "Workflows/\(generation.uuidString).json" }
    public init(generation: UUID, byteCount: Int, sha256: String) { self.generation = generation; self.byteCount = byteCount; self.sha256 = sha256 }
}
