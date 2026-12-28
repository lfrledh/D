import DInference
import Foundation

public typealias ModelAcquisitionDisclosure = EngineAcquisitionDisclosure

/// Stored with the existing task. Retry/resume preserves exactly what was shown;
/// catalog updates do not rewrite this evidence or the execution recipe identity.
public struct ModelAcquisitionSnapshot: Codable, Sendable, Equatable {
    public let catalogID: String
    public let revision: String
    public let recipeIdentity: String
    public let disclosureSHA256: String
    public let disclosure: ModelAcquisitionDisclosure
    public init(entry: ModelCatalogEntry, recipeIdentity: String) throws {
        self.catalogID = entry.id; self.revision = entry.revision; self.recipeIdentity = recipeIdentity
        disclosure = entry.acquisitionDisclosure ?? .unknown
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        disclosureSHA256 = DChecksum.sha256(try encoder.encode(disclosure))
    }
}
