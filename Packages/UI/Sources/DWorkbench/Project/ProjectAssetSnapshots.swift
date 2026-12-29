import DInference
import Foundation

/// Read-only registered facts; no pin, import, media decode, or graph mutation.
public struct ProjectAssetMetadataSnapshot: Sendable, Equatable {
    public var isLanguageOutput: Bool {
        asset.mediaType == WorkflowTextResponseFile.mediaType || record?.metadata["textResponse.v1"] != nil
    }
    public let projectID: UUID
    public let instanceID: UUID
    public let projectName: String
    public let asset: ProjectAsset
    public let record: WorkflowAssetRecord?
    public let job: ProjectJob?
    public let occurrences: [SharedLibraryAssetOccurrence]?
    public let sourceIssue: String?
    public let sourceIssueCode: String?
    public let sourceIssueArguments: [String: String]
    public var request: InferenceRequest? { record?.request ?? job?.request }
    public var requestedSeed: String? {
        guard let request else { return nil }
        switch request.input {
        case .text(let input): return input.seed.map(String.init)
        case .image(let input): return String(input.seed)
        case .audio(let input): return String(input.seed)
        case .video(let input): return String(input.seed)
        case .declared(let call): return call.seed.map(String.init)
        case .pitch: return nil
        }
    }
    public var facts: SharedLibraryAssetFacts {
        let identity = record?.metadata["modelIdentity"] ?? job?.resultMetadata["modelIdentity"]
        let source: SharedLibraryModelSource? = identity.map { .init(kind: .recordedIdentity, value: $0, revision: request?.model.revision) }
            ?? request.map { .init(kind: .localReference, value: $0.model.directory.path, revision: $0.model.revision) }
        return .init(projectID: projectID, instanceID: instanceID, note: asset.note, favorite: asset.isFavorite,
                     width: asset.metadata.width, height: asset.metadata.height, registeredAt: asset.createdAt,
                     model: source, parents: record?.parents, occurrences: occurrences)
    }
    public init(project: ProjectManifest, asset: ProjectAsset, record: WorkflowAssetRecord?, job: ProjectJob?, occurrences: [SharedLibraryAssetOccurrence]?, sourceIssue: String?, sourceIssueCode: String? = nil, sourceIssueArguments: [String: String] = [:]) {
        projectID = project.id; instanceID = project.effectiveInstanceID; projectName = project.name; self.asset = asset
        self.record = record; self.job = job; self.occurrences = occurrences; self.sourceIssue = sourceIssue; self.sourceIssueCode = sourceIssueCode; self.sourceIssueArguments = sourceIssueArguments
    }
}
public struct ProjectAssetEditBaseline: Sendable {
    public let projectID: UUID
    public let instanceID: UUID
    public let assetID: UUID
    public let name: String
    public let note: String
    public let favorite: Bool
    public init(project: ProjectManifest, asset: ProjectAsset) {
        projectID = project.id; instanceID = project.effectiveInstanceID; assetID = asset.id
        name = asset.name; note = asset.note; favorite = asset.isFavorite
    }
    public init(snapshot: ProjectAssetMetadataSnapshot) {
        projectID = snapshot.projectID; instanceID = snapshot.instanceID; assetID = snapshot.asset.id
        name = snapshot.asset.name; note = snapshot.asset.note; favorite = snapshot.asset.isFavorite
    }
}

extension WorkflowAssetCollection {
    public func contains(asset: ProjectAsset) -> Bool {
        let key = "asset:" + asset.id.uuidString
        return !excluded.contains(key) && (legacyAssetIDs.contains(asset.id) || asset.role == .original || included[key] != nil)
    }
    public mutating func set(_ sources: [WorkflowLibrarySource], collected: Bool) throws {
        guard sources.count <= 4096, Set(sources.map(\.key)).count == sources.count else {
            throw DIssue("Invalid asset collection selection.", code: "container.issue.sourceUnavailable")
        }
        for source in sources {
            retained[source.key] = source
            if let existing = included[source.key], existing != source { throw DIssue("Asset identity changed before collection.", code: "container.issue.sourceUnavailable") }
            if collected { included[source.key] = source; excluded.remove(source.key) }
            else { included.removeValue(forKey: source.key); excluded.insert(source.key) }
        }
        guard retained.count <= ProjectStorageBudget.assets, included.count + excluded.count <= ProjectStorageBudget.assets else { throw DIssue("Asset collection size limit reached.", code: "container.issue.collectionLimit") }
    }
}

/// Transient drag payload. Originals are verified read tokens, never fabricated
/// published references. They are registered only on the explicit drop command.
public enum WorkflowLibraryDropItem: Codable, Sendable, Equatable {
    case source(WorkflowLibrarySource)
    case original(ProjectReadOnlyAsset)
}
