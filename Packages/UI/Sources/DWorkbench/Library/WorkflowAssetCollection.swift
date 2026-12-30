import Foundation

/// A reference into retained frozen run content. It does not store a second copy
/// of the value, and its digest covers the complete output before item projection.
public struct WorkflowRuntimeAssetSource: Codable, Sendable, Equatable {
    public let call: WorkflowCallReference
    public let port: String
    public let itemID: String?
    public let outputDigest: String
    public let input: Bool?
    public let wholeValue: Bool?
}

public enum WorkflowLibrarySource: Codable, Sendable, Equatable {
    case asset(WorkflowAssetReference)
    case runtime(WorkflowRuntimeAssetSource)
    public var key: String {
        switch self {
        case .asset(let reference): return "asset:" + reference.assetID.uuidString
        case .runtime(let source):
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return "value:" + DChecksum.sha256((try? encoder.encode(source)) ?? Data())
        }
    }
}

/// Project-owned organization, saved in the existing workflow archive. Initial
/// visibility is captured once; no mtime guess, directory scan or editable tag.
public struct WorkflowAssetCollection: Codable, Sendable, Equatable {
    public let legacyAssetIDs: Set<UUID>
    public let legacyRuntimeKeys: Set<String>
    public var included: [String: WorkflowLibrarySource] = [:]
    public var excluded: Set<String> = []
    public var retained: [String: WorkflowLibrarySource] = [:]
    public init(legacyAssetIDs: Set<UUID>, legacyRuntimeKeys: Set<String>) {
        self.legacyAssetIDs = legacyAssetIDs; self.legacyRuntimeKeys = legacyRuntimeKeys
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(legacyAssetIDs.sorted { $0.uuidString < $1.uuidString }, forKey: .legacyAssetIDs)
        try values.encode(legacyRuntimeKeys.sorted(), forKey: .legacyRuntimeKeys)
        try values.encode(included, forKey: .included)
        try values.encode(excluded.sorted(), forKey: .excluded)
        try values.encode(retained, forKey: .retained)
    }

    public func contains(_ source: WorkflowLibrarySource) -> Bool {
        // One exact key per lookup. Runtime keys encode and hash the full source;
        // reuse it only within this call, never as a stale write-validation cache.
        let key = source.key
        guard !excluded.contains(key) else { return false }
        if included[key] != nil { return true }
        switch source {
        case .asset(let reference): return legacyAssetIDs.contains(reference.assetID)
        case .runtime: return legacyRuntimeKeys.contains(key)
        }
    }
}

public struct WorkflowAssetLibraryOwner: Sendable, Equatable, Codable {
    public let projectID: UUID
    public let instanceID: UUID
    public init(projectID: UUID, instanceID: UUID) { self.projectID = projectID; self.instanceID = instanceID }
}


public struct WorkflowAssetCollectionRule: Codable, Sendable, Equatable {
    public let id: UUID
    public let folderID: UUID?
    /// Nil preserves legacy folder rules without rewriting frozen history.
    public let tagIDs: Set<UUID>?
    public init(id: UUID = UUID(), folderID: UUID? = nil, tagIDs: Set<UUID>? = nil) {
        self.id = id; self.folderID = folderID; self.tagIDs = tagIDs
    }
    private enum CodingKeys: String, CodingKey { case id, folderID, tagIDs }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encodeIfPresent(folderID, forKey: .folderID)
        try c.encodeIfPresent(tagIDs?.sorted { $0.uuidString < $1.uuidString }, forKey: .tagIDs)
    }
}

/// An outbox for organization only, owned by the existing project archive.
/// Membership and local classification have different stores, so acknowledgement
/// follows both idempotent writes. Retrying can never dispatch a workflow.
public struct WorkflowAssetCollectionRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let owner: WorkflowAssetLibraryOwner
    public let sources: [WorkflowLibrarySource]
    public let folderID: UUID?
    public let tagIDs: Set<UUID>?
    public let origin: WorkflowCallReference?
    public let manualID: UUID?
    public var completed = false
    public var error: String? { didSet { errorCode = nil; errorArguments = nil } }
    public var errorCode: String?
    public var errorArguments: [String: String]?
    public init(trigger: String, owner: WorkflowAssetLibraryOwner, sources: [WorkflowLibrarySource], folderID: UUID?, tagIDs: Set<UUID>? = nil, origin: WorkflowCallReference? = nil, manualID: UUID? = nil) throws {
        guard !sources.isEmpty, sources.count <= 4096 else { throw DIssue("Invalid collection request size.", code: "container.issue.collectionLimit") }
        self.owner = owner; self.sources = sources; self.folderID = folderID; self.tagIDs = tagIDs; self.origin = origin; self.manualID = manualID
        id = DChecksum.sha256(Data(trigger.utf8))
    }
    private enum CodingKeys: String, CodingKey { case id, owner, sources, folderID, tagIDs, origin, manualID, completed, error, errorCode, errorArguments }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(owner, forKey: .owner); try c.encode(sources, forKey: .sources)
        try c.encodeIfPresent(folderID, forKey: .folderID)
        try c.encodeIfPresent(tagIDs?.sorted { $0.uuidString < $1.uuidString }, forKey: .tagIDs)
        try c.encodeIfPresent(origin, forKey: .origin); try c.encodeIfPresent(manualID, forKey: .manualID)
        try c.encode(completed, forKey: .completed); try c.encodeIfPresent(error, forKey: .error); try c.encodeIfPresent(errorCode, forKey: .errorCode); try c.encodeIfPresent(errorArguments, forKey: .errorArguments)
    }
}
