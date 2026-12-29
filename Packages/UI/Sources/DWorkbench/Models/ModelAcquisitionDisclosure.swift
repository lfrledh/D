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
    private let legacy: ArchivedModelDisclosure?
    private enum CodingKeys: CodingKey { case catalogID, revision, recipeIdentity, disclosureSHA256, disclosure }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        catalogID = try c.decode(String.self, forKey: .catalogID)
        revision = try c.decode(String.self, forKey: .revision)
        recipeIdentity = try c.decode(String.self, forKey: .recipeIdentity)
        disclosureSHA256 = try c.decode(String.self, forKey: .disclosureSHA256)
        disclosure = try c.decode(ModelAcquisitionDisclosure.self, forKey: .disclosure)
        switch disclosure.version {
        case 1: legacy = try c.decode(ArchivedModelDisclosure.self, forKey: .disclosure)
        case 2: legacy = nil
        default: throw DecodingError.dataCorruptedError(forKey: .disclosure, in: c, debugDescription: "Unsupported acquisition snapshot.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(catalogID, forKey: .catalogID)
        try c.encode(revision, forKey: .revision)
        try c.encode(recipeIdentity, forKey: .recipeIdentity)
        try c.encode(disclosureSHA256, forKey: .disclosureSHA256)
        if let legacy { try c.encode(legacy, forKey: .disclosure) }
        else { try c.encode(disclosure, forKey: .disclosure) }
    }

    public init(entry: ModelCatalogEntry, recipeIdentity: String) throws {
        legacy = nil
        self.catalogID = entry.id; self.revision = entry.revision; self.recipeIdentity = recipeIdentity
        disclosure = entry.acquisitionDisclosure ?? .unknown
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        disclosureSHA256 = DChecksum.sha256(try encoder.encode(disclosure))
    }
}
