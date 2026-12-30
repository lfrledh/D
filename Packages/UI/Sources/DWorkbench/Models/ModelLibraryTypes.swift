import DInference
import Foundation

/// Stable identity of one installation/registration. Catalog ID + revision identifies model content.
public struct ModelID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var description: String { rawValue.uuidString }
}

public struct ImageModelProfile: Codable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let steps: Int
    public let guidanceScale: Float
    public let estimatedPeakBytes: UInt64
    public let maximumPromptTokens: Int
    public static let flux2Klein = ImageModelProfile(width: 512, height: 512, steps: 4,
        guidanceScale: 1, estimatedPeakBytes: 8 * 1024 * 1024 * 1024, maximumPromptTokens: 512)

    public func request(prompt: String, seed: UInt64) -> ImageRequest {
        .init(prompt: prompt, width: width, height: height, steps: steps, guidanceScale: guidanceScale, seed: seed)
    }
}

/// Fixed supported origins; catalog files cannot supply arbitrary credential destinations.
public enum ModelFileSource: String, Codable, Hashable, Sendable { case huggingFace, githubRaw }

public struct ModelFile: Codable, Hashable, Sendable {
    public let path: String
    public let size: UInt64
    /// Legacy Codable key; interpreted using digestAlgorithm for newer catalog files.
    public let sha256: String
    public var digest: String { sha256 }
    public let digestAlgorithm: ModelDigestAlgorithm
    public let sourceRepository: String?
    public let sourceRevision: String?
    public let remotePath: String?
    public let source: ModelFileSource?
    public init(path: String, size: UInt64, sha256: String,
                digestAlgorithm: ModelDigestAlgorithm = .sha256, sourceRepository: String? = nil,
                sourceRevision: String? = nil, remotePath: String? = nil, source: ModelFileSource? = nil) {
        self.path = path; self.size = size; self.sha256 = sha256
        self.digestAlgorithm = digestAlgorithm; self.sourceRepository = sourceRepository
        self.sourceRevision = sourceRevision; self.remotePath = remotePath; self.source = source
    }
    private enum CodingKeys: String, CodingKey { case path, size, sha256, digestAlgorithm, sourceRepository, sourceRevision, remotePath, source }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(path: try values.decode(String.self, forKey: .path),
                  size: try values.decode(UInt64.self, forKey: .size),
                  sha256: try values.decode(String.self, forKey: .sha256),
                  digestAlgorithm: try values.decodeIfPresent(ModelDigestAlgorithm.self, forKey: .digestAlgorithm) ?? .sha256,
                  sourceRepository: try values.decodeIfPresent(String.self, forKey: .sourceRepository),
                  sourceRevision: try values.decodeIfPresent(String.self, forKey: .sourceRevision),
                  remotePath: try values.decodeIfPresent(String.self, forKey: .remotePath),
                  source: try values.decodeIfPresent(ModelFileSource.self, forKey: .source))
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(path, forKey: .path); try values.encode(size, forKey: .size)
        try values.encode(sha256, forKey: .sha256)
        if digestAlgorithm != .sha256 { try values.encode(digestAlgorithm, forKey: .digestAlgorithm) }
        try values.encodeIfPresent(sourceRepository, forKey: .sourceRepository)
        try values.encodeIfPresent(sourceRevision, forKey: .sourceRevision)
        try values.encodeIfPresent(remotePath, forKey: .remotePath)
        try values.encodeIfPresent(source, forKey: .source)
    }
}

public enum ModelDigestAlgorithm: String, Codable, Hashable, Sendable { case sha256, gitBlobSHA1 }
public enum ModelPreparation: String, Codable, Hashable, Sendable { case none, required }

public struct ModelCatalogEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let repository: String
    public let revision: String
    public let files: [ModelFile]
    public let imageProfile: ImageModelProfile?
    /// Workflow operationID, despite the legacy property name.
    public let workflowProfileID: String?
    /// Adapter model choice (for example text:<revision>), distinct from operationID.
    public let workflowIdentity: String?
    public let preparation: ModelPreparation
    /// Fixed prepared recipes supported for local addition, never offered as downloads.
    public let localPreparedOnly: Bool
    public let modelSpec: String
    public let memoryGuidance: String
    public let provenance: String?
    public let acquisitionDisclosure: ModelAcquisitionDisclosure?
    // Derived from the application index, never accepted from persisted or imported entries.
    private(set) var installationDeclaration: EngineDeclaration?
    public var totalBytes: UInt64 { files.reduce(0) { $0 + $1.size } }
    public init(id: String, title: String, repository: String, revision: String, files: [ModelFile],
                imageProfile: ImageModelProfile? = nil, workflowProfileID: String? = nil,
                workflowIdentity: String? = nil, preparation: ModelPreparation = .none,
                modelSpec: String = "固定版本模型文件", memoryGuidance: String = "运行所需内存取决于所选设备与任务；安装后仍需验证执行引擎。",
                provenance: String? = nil, acquisitionDisclosure: ModelAcquisitionDisclosure? = nil, localPreparedOnly: Bool = false) {
        self.id = id; self.title = title; self.repository = repository; self.revision = revision
        self.files = files; self.imageProfile = imageProfile; self.workflowProfileID = workflowProfileID
        self.workflowIdentity = workflowIdentity; self.preparation = preparation; self.localPreparedOnly = localPreparedOnly
        self.modelSpec = modelSpec; self.memoryGuidance = memoryGuidance; self.provenance = provenance; self.acquisitionDisclosure = acquisitionDisclosure
        bindInstallation(in: DeclaredModel.supplied)
    }

    /// Keep the recorded label for history and identity checks. Only an exact
    /// installed declaration is entitled to supply the current display name.
    public var displayTitle: String { installationDeclaration?.display.name ?? title }

    mutating func bindInstallation(in declarations: [EngineDeclaration]) {
        installationDeclaration = declarations.first {
            $0.id == id && $0.repository == repository && $0.revision == revision
                && $0.requiresAssembly == (preparation == .required)
                && ($0.assembly == .localComponentSet) == localPreparedOnly
                && matchesPinnedFiles($0.installationFiles.sorted { $0.path < $1.path })
        }
    }
    private enum CodingKeys: String, CodingKey {
        case id, title, repository, revision, files, imageProfile, workflowProfileID, workflowIdentity
        case preparation, modelSpec, memoryGuidance, provenance, acquisitionDisclosure, localPreparedOnly
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id), title: try values.decode(String.self, forKey: .title),
                  repository: try values.decode(String.self, forKey: .repository), revision: try values.decode(String.self, forKey: .revision),
                  files: try values.decode([ModelFile].self, forKey: .files),
                  imageProfile: try values.decodeIfPresent(ImageModelProfile.self, forKey: .imageProfile),
                  workflowProfileID: try values.decodeIfPresent(String.self, forKey: .workflowProfileID),
                  workflowIdentity: try values.decodeIfPresent(String.self, forKey: .workflowIdentity),
                  preparation: try values.decodeIfPresent(ModelPreparation.self, forKey: .preparation) ?? .none,
                  modelSpec: try values.decodeIfPresent(String.self, forKey: .modelSpec) ?? "固定版本模型文件",
                  memoryGuidance: try values.decodeIfPresent(String.self, forKey: .memoryGuidance) ?? "运行所需内存取决于设备与任务。",
                  provenance: try values.decodeIfPresent(String.self, forKey: .provenance),
                  acquisitionDisclosure: try values.decodeIfPresent(ModelAcquisitionDisclosure.self, forKey: .acquisitionDisclosure),
                  localPreparedOnly: try values.decodeIfPresent(Bool.self, forKey: .localPreparedOnly) ?? false)
    }
}

/// Selection admits verified files for an existing workflow route. Runtime
/// availability remains a separate concern checked when execution begins.
public enum ModelLibrarySelection {
    public static func canUse(_ record: ModelRecord, entry: ModelCatalogEntry?, hasPendingAction: Bool) -> Bool {
        guard record.registrationState == .registered, record.state == .installed, record.availability == .available,
              !hasPendingAction, WorkbenchModelAvailability.offers(catalogID: record.catalogID),
              let entry, entry.id == record.catalogID,
              entry.revision == record.revision, entry.preparation == .none else { return false }
        if CompiledTextRegistration.claims(entry) {
            return CompiledTextRegistration.matchingEntry(entry)?.offered == true
        }
        if entry.workflowProfileID == nil && entry.workflowIdentity == nil {
            return ModelLibrary.imageWithoutWorkflowFields(entry)
        }
        return entry.availableDeclaration != nil
    }
}

/// Workbench availability is independent of installed bytes and historical registration.
public enum WorkbenchModelAvailability {
    public static func offers(catalogID: String) -> Bool {
        (catalogID != FluxDevRegistration.id || FluxDevRegistration.offered) &&
        CompiledTextRegistration.all.first(where: { $0.id == catalogID })?.offered != false &&
        CompiledImageRegistration.all.first(where: { $0.id == catalogID })?.offered != false &&
        DeclaredModel.permitsInstallation(catalogID) &&
            TextModelProfiles.definitions.first(where: { $0.catalogID == catalogID })?.offered != false
    }

    public static func offers(descriptorID: String) -> Bool {
        if let model = DeclaredModel.supplied.first(where: { $0.id == descriptorID || $0.repository == descriptorID }) {
            return model.offered
        }
        if descriptorID == FluxDevRegistration.id { return FluxDevRegistration.offered }
        if let text = CompiledTextRegistration.all.first(where: { $0.id == descriptorID }) { return text.offered }
        if let image = CompiledImageRegistration.all.first(where: { $0.id == descriptorID }) { return image.offered }
        if let text = TextModelProfiles.definitions.first(where: { $0.profile.id == descriptorID }) { return text.offered }
        return !RetiredEditorIdentities.descriptors.contains(descriptorID)
    }

    public static func offers(configurationIdentity: String) -> Bool {
        if let offered = DeclaredModel.availability[configurationIdentity] { return offered }
        if configurationIdentity == "image:" + FluxDevRegistration.revision { return FluxDevRegistration.offered }
        if let image = CompiledImageRegistration.all.first(where: { "image:" + $0.revision == configurationIdentity }) { return image.offered }
        if configurationIdentity.hasPrefix("text:") {
            if let text = CompiledTextRegistration.identity(configurationIdentity) { return text.offered }
            return TextModelProfiles.byRevision[String(configurationIdentity.dropFirst(5))]?.offered != false
        }
        return !RetiredEditorIdentities.configurations.contains(configurationIdentity)
    }
}

extension ModelCatalogEntry {
    /// An independently compiled local implementation may use user-supplied
    /// files without claiming a public download endpoint for its repository.
    public var acceptsDownload: Bool {
        ModelCatalog.publicInventory.contains(self) && transferable
    }

    var transferable: Bool {
        guard !repository.hasPrefix("local-only/"), !localPreparedOnly, revision.utf8.count == 40,
              WorkbenchModelAvailability.offers(catalogID: id) else { return false }
        if CompiledTextRegistration.claims(self) {
            return !repository.hasPrefix("local-only/") && CompiledTextRegistration.matchingEntry(self)?.offered == true
        }
        return !CompiledImageRegistration.all.contains { $0.id == id }
    }
}

public enum ModelCatalog {
    static let publicInventory = (try? entries()) ?? []

    public static func isPitch(_ entry: ModelCatalogEntry) -> Bool {
        entry.availableDeclaration?.tasks.contains { $0.task == .pitch } == true
    }
    public static let flux2ID = "flux2-klein-4b-q8"
    public static func entries() throws -> [ModelCatalogEntry] { try DeclaredModel.inventory() }
    public static func flux2() throws -> ModelCatalogEntry {
        guard let row = try FrozenModelCatalog.entries().first(where: { $0.id == flux2ID }),
              let declaration = try DeclaredModel.catalog.get().models.first(where: { $0.id == row.id }) else {
            throw ModelLibraryError.invalidCatalog("缺少固定模型清单。", presentationCode: "model.failure.fixedManifestMissing")
        }
        guard row.repository == declaration.repository, row.revision == declaration.revision,
              let task = declaration.tasks.first, row.imageProfile == .flux2Klein,
              row.files == DeclaredModel(model: declaration, schema: task).entry.files else {
            throw ModelLibraryError.invalidCatalog("模型清单与已验证版本不符。", presentationCode: "model.failure.fixedManifestMismatch")
        }
        return row
    }
}

public enum ModelInstallationState: String, Codable, Sendable {
    case registered, queued, downloading, pausing, paused, verifying, publishing, installed, preparationRequired, failed
}
public enum ModelAvailability: String, Codable, Sendable { case available, unavailable, needsAuthorization }
public enum ModelLocationIssue: String, Codable, Sendable { case missingFiles, offlineDrive, fileAuthorization, recordChanged }
// ModelRecord requires this closed enum when decoding. Older clients reject
// indexes containing foreignLibrary before they can rewrite away its grant.
public enum ModelStorageKind: String, Codable, Sendable { case managed, external, foreignLibrary }

/// Numeric context for the existing space failure; the original diagnostic stays intact.
public struct ModelSpaceFailure: Codable, Sendable, Equatable {
    public let required: UInt64
    public let available: UInt64
    public init?(error: any Error) {
        guard case ModelLibraryError.insufficientSpace(let required, let available) = error else { return nil }
        self.required = required; self.available = available
    }
}

public struct ModelRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: ModelID
    public let catalogID: String
    public let revision: String
    public var storage: ModelStorageKind
    public var state: ModelInstallationState
    public var availability: ModelAvailability
    public var downloadedBytes: UInt64
    public private(set) var totalBytes: UInt64
    public var error: String? { didSet { spaceFailure = nil; errorCode = nil; errorArguments = nil } }
    public var errorCode: String?
    public var errorArguments: [String: String]?
    public var spaceFailure: ModelSpaceFailure?
    public var locationIssue: ModelLocationIssue?
    public var directory: URL?
    public var activeLeaseCount: Int
    public var registrationState: ModelRegistrationState = .registered
    func replacingTotalBytes(_ value: UInt64) -> Self { var copy = self; copy.totalBytes = value; return copy }
    public init(id: ModelID, catalogID: String, revision: String, storage: ModelStorageKind,
                state: ModelInstallationState, availability: ModelAvailability, downloadedBytes: UInt64,
                totalBytes: UInt64, error: String?, directory: URL?, activeLeaseCount: Int,
                registrationState: ModelRegistrationState = .registered, errorCode: String? = nil, errorArguments: [String: String]? = nil) {
        self.id = id; self.catalogID = catalogID; self.revision = revision; self.storage = storage
        self.state = state; self.availability = availability; self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes; self.error = error; self.directory = directory
        self.activeLeaseCount = activeLeaseCount; self.registrationState = registrationState
        self.errorCode = errorCode; self.errorArguments = errorArguments
    }
    private enum CodingKeys: String, CodingKey {
        case id, catalogID, revision, storage, state, availability, downloadedBytes, totalBytes, error, directory, activeLeaseCount, registrationState, locationIssue, spaceFailure, errorCode, errorArguments
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let state = try c.decode(ModelInstallationState.self, forKey: .state)
        self.init(id: try c.decode(ModelID.self, forKey: .id), catalogID: try c.decode(String.self, forKey: .catalogID),
            revision: try c.decode(String.self, forKey: .revision), storage: try c.decode(ModelStorageKind.self, forKey: .storage),
            state: state, availability: try c.decode(ModelAvailability.self, forKey: .availability),
            downloadedBytes: try c.decode(UInt64.self, forKey: .downloadedBytes), totalBytes: try c.decode(UInt64.self, forKey: .totalBytes),
            error: try c.decodeIfPresent(String.self, forKey: .error), directory: try c.decodeIfPresent(URL.self, forKey: .directory),
            activeLeaseCount: try c.decode(Int.self, forKey: .activeLeaseCount),
            registrationState: try c.decodeIfPresent(ModelRegistrationState.self, forKey: .registrationState) ?? (state == .installed ? .registered : .unregistered))
        locationIssue = try c.decodeIfPresent(ModelLocationIssue.self, forKey: .locationIssue)
        spaceFailure = try c.decodeIfPresent(ModelSpaceFailure.self, forKey: .spaceFailure)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        errorArguments = try c.decodeIfPresent([String: String].self, forKey: .errorArguments)
    }
}

/// A read-only projection. Neither a display path nor a free-space estimate grants access.
public struct ModelStorageStatus: Sendable, Equatable {
    public enum State: Sendable { case unconfigured, connected, disconnected }
    public enum SpaceIssue: Sendable { case disconnected, inaccessible, unavailable }
    public struct Reference: Sendable, Equatable {
        public let id: ModelID
        public let volumeUUID: String?
        public let volumeName: String?
    }
    public let state: State
    public let rootURL: URL?
    public let connectedRootID: UUID?
    public let external: [Reference]
    public let foreign: [Reference]
    public let downloadURL: URL?
    public let volumeName: String?
    public let volumeUUID: String?
    public let capacitySource: URL?
    public let availableBytes: UInt64?
    public let spaceIssue: SpaceIssue?
    public var needsReselection: Bool { state == .disconnected }
    let sourceIdentity: ModelFileIdentity?
    public func sameTarget(as other: Self) -> Bool {
        state == other.state && connectedRootID == other.connectedRootID &&
            rootURL == other.rootURL && downloadURL == other.downloadURL && volumeUUID == other.volumeUUID &&
            capacitySource == other.capacitySource && sourceIdentity?.device == other.sourceIdentity?.device && sourceIdentity?.inode == other.sourceIdentity?.inode
    }
}

public struct ModelLibrarySnapshot: Sendable, Equatable {
    public var holdsNewDownloads: Bool {
        queueError != nil || queueState == .paused || (queueState == .waitingForResume && hasQueueWork)
    }

    public var hasQueueWork: Bool {
        let snapshot = self
        return snapshot.downloads.contains { task in
            if task.state.isActive || task.preparationRunning == true { return true }
            guard !snapshot.attachmentRecoveryModelIDs.contains(task.resourceID.modelID),
                  let resource = snapshot.resources.first(where: { $0.id == task.resourceID }),
                  resource.ownsDownload(task) else { return false }
            switch task.state {
            case .queued, .waitingRetry: return true
            case .paused: return snapshot.queueState == .waitingForResume
            case .completed:
                return task.hasPreparationConsent && task.preparedResourceID == nil && task.postActionError == nil
            default: return false
            }
        }
    }

    public let revision: UInt64
    public let rootURL: URL?
    /// A remembered path may survive a lost grant. This non-persistent token
    /// identifies the actual open, locked root, including same-path reconnects.
    public var connectedRootID: UUID? = nil
    public let catalog: [ModelCatalogEntry]
    public let records: [ModelRecord]
    public let downloadCredentialConnected: Bool
    public let copyProgress: ModelCopyProgress?
    public var resources: [ModelResource] = []
    public var downloads: [ModelDownloadTask] = []
    public var queueState: ModelDownloadQueueState = .waitingForResume
    public var queueError: String? = nil
    public var queueErrorCode: String? = nil
    public var queueErrorArguments: [String: String]? = nil
    public var attachmentRecoveryIssue: DIssue? = nil
    public var attachmentRecoveryRecord: ModelAttachmentRecoveryRecord? = nil
    public var attachmentRecoveryModelIDs: Set<ModelID> = []
    public var attachmentFinalizationIssues: [ModelID: DIssue] = [:]

    // Only the owning library supplies the immutable inventory it validated.
    // Detached snapshots must authenticate against the bundled catalog.
    var inventory: [ModelCatalogEntry] = ModelCatalog.publicInventory
    public func permitsDownload(_ entry: ModelCatalogEntry) -> Bool {
        entry.transferable && catalog.contains(entry) && inventory.contains(entry)
    }
}

/// The exact library-wide journal shown by the recovery banner.
public struct ModelAttachmentRecoveryRecord: Sendable, Equatable {
    let name: String
    let stateDirectory: URL
    let identity: ModelFileIdentity?
    let managedRoot: ModelFileIdentity?
    public var canSetAside: Bool { identity != nil }
}

/// Freezes the journal and any eligible staging directory before confirmation.
public struct ModelAttachmentSetAsideConfirmation: Sendable {
    struct Stage: Codable, Sendable, Equatable {
        let path: String
        let identity: ModelFileIdentity
        let parentIdentity: ModelFileIdentity
        let files: [String: ModelFileIdentity]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path == rhs.path && lhs.identity == rhs.identity &&
                lhs.parentIdentity.sameNode(rhs.parentIdentity) && lhs.files == rhs.files
        }
    }

    let record: ModelAttachmentRecoveryRecord
    let stage: Stage?
    let skippedStage: String?
    var pendingIntent: ModelFileIdentity? = nil
    var journalArchived = false
    var stageArchived = false
    var stageObserved: ModelFileIdentity? = nil
}

public struct ModelCopyProgress: Sendable, Equatable {
    public let sourceID: ModelID
    public let copiedBytes: UInt64
    public let totalBytes: UInt64
}

public struct ModelUsageLease: Sendable {
    public let id: UUID
    public let modelID: ModelID
    public let reference: ModelReference
}

public enum ModelLibraryError: Error, LocalizedError, Sendable {
    case invalidCatalog(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case unavailable(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case busy(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case unsafePath(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case operationPaused
    case unsupportedLocalFiles
    case libraryLocationRequired
    case fileAccess(reason: String, code: Int32, presentationCode: String? = nil, arguments: [String: String] = [:])
    case integrity(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case download(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case accessDenied(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case storage(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case insufficientSpace(required: UInt64, available: UInt64)
    /// Presentation metadata does not change the typed failure or its raw diagnostic.
    public var presentation: DIssue {
        let code: String
        let arguments: [String: String]
        switch self {
        case .invalidCatalog(_, let supplied, let values): code = supplied ?? "model.failure.invalidCatalog"; arguments = values
        case .unavailable(_, let supplied, let values): code = supplied ?? "model.failure.unavailable"; arguments = values
        case .busy(_, let supplied, let values): code = supplied ?? "model.failure.busy"; arguments = values
        case .unsafePath(_, let supplied, let values): code = supplied ?? "model.failure.unsafePath"; arguments = values
        case .integrity(_, let supplied, let values): code = supplied ?? "model.failure.integrity"; arguments = values
        case .download(_, let supplied, let values): code = supplied ?? "model.failure.download"; arguments = values
        case .accessDenied(_, let supplied, let values): code = supplied ?? "model.failure.accessDenied"; arguments = values
        case .storage(_, let supplied, let values): code = supplied ?? "model.failure.storage"; arguments = values
        case .operationPaused: code = "model.failure.operationPaused"; arguments = [:]
        case .unsupportedLocalFiles: code = "modelManagement.local.noSupportedModel"; arguments = [:]
        case .libraryLocationRequired: code = "modelManagement.local.libraryLocationRequired"; arguments = [:]
        case .fileAccess(_, let value, let supplied, let values):
            code = supplied ?? "model.failure.fileAccess"; arguments = supplied == nil ? ["code": String(value)] : values
        case .insufficientSpace(let required, let available):
            code = "model.failure.insufficientSpaceBytes"; arguments = ["required": String(required), "available": String(available)]
        }
        return DIssue(errorDescription ?? "", code: code, arguments: arguments)
    }
    public var errorDescription: String? {
        switch self {
        case .invalidCatalog(let reason, _, _), .unavailable(let reason, _, _), .busy(let reason, _, _), .unsafePath(let reason, _, _),
             .integrity(let reason, _, _), .download(let reason, _, _), .accessDenied(let reason, _, _), .storage(let reason, _, _): reason
        case .unsupportedLocalFiles: "No complete supported model recipe matches this folder. Check the exact model, components and file sizes."
        case .libraryLocationRequired: "Choose a model library location before copying."
        case .operationPaused: "操作已暂停，可稍后继续。"
        case .fileAccess(let reason, _, _, _): reason
        case .insufficientSpace(let required, let available):
            "Insufficient model storage: required free bytes \(required), available bytes \(available)."
        }
    }
}


/// A local copy and an execution registration have different command identities.
/// Legacy copies retain the UUID of their original installation without rewriting projects.
public struct ModelResourceID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var description: String { rawValue.uuidString }
    public var modelID: ModelID { .init(rawValue: rawValue) }
}
public enum ModelRegistrationState: String, Codable, Sendable { case unregistered, pending, registered }
public enum ModelResourceFileState: String, Codable, Sendable { case partial, unchecked, verified, invalid, deleting, deleted }
public enum ModelResourceOrigin: String, Codable, Sendable { case download, local, prepared, legacy, foreignLibrary }
public enum ModelResourceRole: String, Codable, Sendable { case original, execution }
public enum ModelDownloadQueueState: String, Codable, Sendable { case running, paused, waitingForResume }
public enum ModelDownloadPostAction: String, Codable, Sendable { case filesOnly, register }
public enum ModelDownloadState: String, Codable, Sendable {
    case queued, downloading, verifying, publishing, waitingRetry, paused, failed, completed, cancelled
    public var isTerminal: Bool { [.failed, .completed, .cancelled].contains(self) }
    public var isActive: Bool { [.downloading, .verifying, .publishing].contains(self) }
}
public struct ModelResourceEvent: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public let action: String
    public let date: Date?
    public let result: String?
}
/// One current file owner; removing history never restores an older request.
public struct ModelDownloadOwnership: Codable, Sendable, Equatable {
    public let taskID: UUID
    public let attemptID: UUID
    public let generation: UUID
    public init(_ task: ModelDownloadTask) {
        taskID = task.id; attemptID = task.attemptID; generation = task.generation
    }
    public func matches(_ task: ModelDownloadTask) -> Bool {
        taskID == task.id && attemptID == task.attemptID && generation == task.generation
    }
}
public struct ModelResourceControl: Codable, Sendable, Equatable {
    public var fileState: ModelResourceFileState
    public var downloadOwner: ModelDownloadOwnership?
    public var origin: ModelResourceOrigin
    public var role: ModelResourceRole = .original
    public var parentResourceID: ModelResourceID?
    public var executionRevision: String?
    public var retryNotBefore: Date?
    /// Explicit removal revokes a queued completion even after cold reopen.
    public var automaticRegistrationRevoked: Bool?
    public var preparationRecipe: String?
    /// Consent is for this exact preparation recipe, not a global memory preference.
    public var weightPreparationConsent: String?
    /// An explicitly accepted independent copy; old frozen requests retain their identity.
    public var executionCopyID: ModelID?
    public var requiredPaths: [String]?
    public var requiresTokenizerUpgrade: Bool?
    public var lastVerified: Date?
    public var lastAccessCheck: Date?
    public var events: [ModelResourceEvent] = []
    public init(fileState: ModelResourceFileState, origin: ModelResourceOrigin) {
        self.fileState = fileState; self.origin = origin
    }
}
public struct ModelResource: Identifiable, Sendable, Equatable {
    public var id: ModelResourceID { .init(rawValue: record.id.rawValue) }
    public let record: ModelRecord
    public let control: ModelResourceControl
    /// Shared by queue presentation and dispatch. Only the persisted owner
    /// can resume. A queued transfer may have published before an interruption.
    public func needsCompletionReceipt(_ task: ModelDownloadTask) -> Bool {
        task.state == .paused && control.fileState == .verified && ownsDownload(task)
    }
    public func ownsDownload(_ task: ModelDownloadTask) -> Bool {
        guard id == task.resourceID, record.catalogID == task.catalogID, record.storage == .managed,
              control.downloadOwner?.matches(task) == true, WorkbenchModelAvailability.offers(catalogID: task.catalogID),
              control.fileState != .deleted, control.fileState != .deleting else { return false }
        guard record.availability == .available else { return false }
        if task.state == .paused {
            let published = [.installed, .preparationRequired].contains(record.state)
            if control.fileState == .verified {
                // A completion receipt can fail after atomic publication. Resume
                // must verify that installation in place before any post-action.
                return published && task.errorCode == "model.failure.completionSaveUnconfirmed"
            }
            return !published
        }
        return true
    }
    /// Provenance is independent of location and deletion authority.
    public var fileUse: ModelFileUse {
        if record.storage == .foreignLibrary { return .foreignLibrary }
        if record.storage == .managed || control.origin == .prepared || control.origin == .download { return .copy }
        return control.origin == .local ? .original : .unrecorded
    }
}
public enum ModelFileUse: String, Sendable { case original, copy, unrecorded, foreignLibrary }
public struct ModelDownloadTask: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let resourceID: ModelResourceID
    public let catalogID: String
    public private(set) var recipeIdentity: String
    public var state: ModelDownloadState
    public var postAction: ModelDownloadPostAction
    public var attemptID: UUID
    public var generation: UUID
    public var attempts: Int
    public var automaticRetries: Int
    public var earliestRetry: Date?
    public var error: String? { didSet { spaceFailure = nil; errorCode = nil; errorArguments = nil } }
    public var errorCode: String?
    public var errorArguments: [String: String]?
    public var spaceFailure: ModelSpaceFailure?
    public var firstError: String? { didSet { firstSpaceFailure = nil; firstErrorCode = nil; firstErrorArguments = nil } }
    public var firstErrorCode: String?
    public var firstErrorArguments: [String: String]?
    public var firstSpaceFailure: ModelSpaceFailure?
    public var postActionError: String? { didSet { postActionErrorCode = nil; postActionErrorArguments = nil } }
    public var postActionErrorCode: String?
    public var postActionErrorArguments: [String: String]?
    public let createdAt: Date?
    public let acquisitionSnapshot: ModelAcquisitionSnapshot?
    public var completedAt: Date?
    /// Explicit download confirmation authorizes this exact recipe's additional
    /// managed preparation. Missing historical fields never imply consent.
    public var preparationConsent: String?
    public var preparationRunning: Bool?
    public var preparedResourceID: ModelResourceID?
    public var hasPreparationConsent: Bool {
        postAction == .register && preparationConsent == recipeIdentity
    }
    func upgradingRecipe(_ value: String) -> Self {
        var copy = self; copy.recipeIdentity = value
        // Reject UI commands captured against the former recipe; attempt identity
        // changes only when the existing scheduler actually dispatches work.
        copy.generation = UUID()
        return copy
    }
    public init(resourceID: ModelResourceID, catalogID: String, recipeIdentity: String,
                postAction: ModelDownloadPostAction, createdAt: Date? = Date(), acquisitionSnapshot: ModelAcquisitionSnapshot? = nil) {
        id = UUID(); self.resourceID = resourceID; self.catalogID = catalogID; self.recipeIdentity = recipeIdentity
        state = .queued; self.postAction = postAction; attemptID = UUID(); generation = UUID()
        attempts = 0; automaticRetries = 0; self.createdAt = createdAt; self.acquisitionSnapshot = acquisitionSnapshot
    }
}

/// Only classified transport errors may schedule another attempt. No URL or token is retained.
struct ModelTransientDownloadError: LocalizedError, Sendable {
    let status: Int?
    let retryAfter: Date?
    var errorDescription: String? { status.map { "Temporary server failure (HTTP \($0))." } ?? "Temporary connection failure." }
}

/// Existing project configuration is inventory evidence, not a managed download.
public struct ModelReadOnlyConfiguration: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let identity: String
    public let location: URL?
    public let selectable: Bool
    public init(id: String, title: String, identity: String, location: URL?, selectable: Bool = false) {
        self.id = id; self.title = title; self.identity = identity; self.location = location; self.selectable = selectable
    }
}

/// Captured by an explicit directory chooser; submitting rechecks the physical root.
public struct ModelLocalFileSelection: Sendable, Equatable {
    public let directory: URL
    public let catalogID: String
    public let revision: String
    public let prepared: Bool
    public let supportsOriginal: Bool
    public let estimatedBytes: UInt64?
    let rootIdentity: ModelFileIdentity
    public var preparationBytes: UInt64? = nil
    /// Raw LTX model/encoder folders have no application-owned pack marker.
    /// Present only while choosing two separately authorised roots. Never
    /// restore an installation from these transient chooser locations.
    var components: ComponentSources?
    struct ComponentSources: Sendable, Equatable {
        let primary: String
        let supplemental: String
        let primaryGrant: Data
        var secondaryGrant: Data?
        var other: URL?
        var identity: ModelFileIdentity?
        var tree: ModelRequiredTree?
    }
    public var requiresComponent: Bool { components != nil }
    public var needsComponent: Bool { requiresComponent && components?.other == nil }
    public var componentDirectory: URL? { components?.other }
    public var splitVideoSource = false
    public var textEncoderDirectory: URL? = nil
    var textEncoderRootIdentity: ModelFileIdentity? = nil
    // Captured by an explicit folder selection, never written to either library.
    var originalTree: ModelRequiredTree?
    // Parent permission belongs only to the live chooser. An explicit addition
    // creates the normal independent, read-only bookmark for the selected child.
    struct Discovery: Sendable, Equatable {
        let bookmark: Data
        let parent: ModelFileIdentity
        let relativePath: String
        let added: Bool
    }
    var discovery: Discovery?
    public var discoveredPath: String? { discovery?.relativePath }
    public var previouslyAdded: Bool { discovery?.added == true }
    var foreignSource: ForeignSource?
    struct ForeignSource: Equatable, Sendable {
        let grant: ForeignGrant
        let tree: ModelRequiredTree
    }
    // Persisted only on explicit read-only registration. The bookmark is
    // scoped to the chosen parent, never to an Installations child.
    struct ForeignGrant: Codable, Equatable, Sendable {
        let bookmark: Data
        let selectedRoot: ModelFileIdentity
        let owner: UUID
        let root: ModelFileIdentity
        let installations: ModelFileIdentity
        let installationName: String
        let marker: ModelFileIdentity
        let lock: ModelFileIdentity
        // Keep volume evidence independent of a bookmark that may expire.
        var volumeUUID: String?
    }
    public var isForeignInstallation: Bool { foreignSource != nil }
    public var requiresIndependentCopy: Bool { isForeignInstallation && !supportsOriginal }
    public var needsTextEncoder: Bool { splitVideoSource && textEncoderDirectory == nil }
}

extension ModelLibrarySnapshot {
    /// Pure inventory projection. Explicit installation preferences take precedence
    /// at the caller; raw provenance never competes with runnable prepared output.
    public func uniqueRunnableResource(identity: String) -> ModelResource? {
        let values = runnableResources(identity: identity)
        return values.count == 1 ? values.first : nil
    }
    public func runnableResources(identity: String) -> [ModelResource] {
        guard WorkbenchModelAvailability.offers(configurationIdentity: identity) else { return [] }
        return resources.filter { resource in
            guard resource.record.registrationState == .registered, resource.record.state == .installed,
                  WorkbenchModelAvailability.offers(catalogID: resource.record.catalogID),
                  resource.record.availability == .available, resource.control.fileState == .verified,
                  let entry = catalog.first(where: { $0.id == resource.record.catalogID && $0.revision == resource.record.revision }) else { return false }
            if CompiledTextRegistration.claims(entry) {
                return resource.control.role != .execution && entry.preparation == .none && entry.workflowIdentity == identity &&
                    CompiledTextRegistration.matchingEntry(entry)?.offered == true
            }
            guard inventory.contains(entry), entry.workflowIdentity == identity else { return false }
            if resource.control.role == .execution {
                guard let revision = resource.control.executionRevision, !revision.isEmpty else { return false }
                return entry.preparation == .required && identity.split(separator: ":", maxSplits: 1).last.map(String.init) == revision
            }
            return entry.preparation == .none
        }
    }
}

// Failure presentation travels with its owner; assigning a replacement raw error
// clears obsolete metadata. No display text is used to infer identity or retry state.
extension ModelRecord {
    mutating func retainFailure(_ failure: any Error) {
        error = failure.localizedDescription
        let issue = DIssue.presentation(for: failure)
        errorCode = issue?.code ?? "modelManagement.operationFailed"
        errorArguments = issue?.arguments
        spaceFailure = ModelSpaceFailure(error: failure)
    }
}

/// One file-use decision for an exact model and execution method. Space figures are
/// logical retained bytes and conservative write headroom, not APFS exclusive size.
public struct ModelFilePreparationProposal: Identifiable, Sendable {
    public let id: UUID
    public let entryToken: UUID
    public let source: ModelReference
    public let catalogID: String
    public let sourceID: ModelID?
    public let reusableCopyID: ModelID?
    public let destination: URL?
    public let retainedBytes: UInt64
    public let additionalBytes: UInt64
    public let requiredFreeBytes: UInt64
    public let availableBytes: UInt64?
    public let alreadyAuthorized: Bool
    public let retainedFilesDescriptionKey: String?
    let conversionReceipt: String
    let sourceRoot: ModelFileIdentity
    let sourceTree: ModelRequiredTree

    func validates(_ entry: ModelCatalogEntry, directory: ModelDirectory, recipe: String) throws -> Bool {
        guard conversionReceipt == recipe, catalogID == entry.id, source.revision == entry.revision,
              directory.identity.sameNode(sourceRoot) else { return false }
        return try directory.requiredTree(paths: Set(entry.files.map(\.path))) == sourceTree
    }
}

/// Logical file roles for a newly created copy. Actual acquisition still checks
/// file identities, reuse and free space on the destination volume.
public struct ModelFolderUsage: Equatable, Sendable {
    let retainedOriginalBytes: UInt64?
    let preparedBytes: UInt64?

    init(preparation: ModelPreparation, sourceBytes: UInt64, preparedBytes: UInt64?) {
        retainedOriginalBytes = preparation == .none ? sourceBytes : nil
        self.preparedBytes = preparedBytes
    }

    public var mayNeedPreparedCopy: Bool {
        retainedOriginalBytes != nil && (preparedBytes ?? 0) > 0
    }

    public var copyBytes: UInt64? {
        guard let retainedOriginalBytes else { return preparedBytes }
        let (sum, overflow) = retainedOriginalBytes.addingReportingOverflow(preparedBytes ?? 0)
        return overflow ? nil : sum
    }
}

extension ModelCatalogEntry {
    public var requiresFormatConversion: Bool { ModelConvertedPackage.applies(self) }
    public var preparesAdditionalFiles: Bool { ModelAttachment.requiresInspection(self) }
    public var retainedFilesDescriptionKey: String? {
        guard preparesAdditionalFiles else { return nil }
        return (try? ModelAttachment(self))?.retainedFilesDescriptionKey
    }

    public var folderUsage: ModelFolderUsage {
        let output: UInt64?
        if localPreparedOnly {
            // A complete pack includes all source components and its manifest.
            output = ModelLibrary.preparedPackBytes(for: self)
        } else {
            output = additionalPreparationBytes
        }
        return ModelFolderUsage(preparation: preparation, sourceBytes: totalBytes, preparedBytes: output)
    }

    /// Additional managed output retained beside downloaded source files.
    /// Numeric conversions pin their budget to a signed file inventory.
    /// Folder assembly retains the source bytes and its exact marker.
    /// Actual local preparation rechecks its source and write budget.
    public var additionalPreparationBytes: UInt64? {
        if let profile = ModelVideoPreparation.profile(for: self),
           let marker = try? ModelVideoPreparation.marker(profile: profile, revision: revision) {
            let (bytes, overflow) = totalBytes.addingReportingOverflow(UInt64(marker.count))
            return overflow ? nil : bytes
        }
        return pinnedOutputBytes
    }
}

public struct ModelFileSpace: Sendable, Equatable {
    public let destination: URL?
    public let retainedBytes: UInt64
    public let additionalBytes: UInt64
    public let requiredFreeBytes: UInt64
    public let availableBytes: UInt64?
}
