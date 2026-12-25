import DInference
import Foundation

/// Stable document identity, independent of the application name and bundle identifier.
public enum ProjectPackageFormat {
    public static let filenameExtension = "dproject"
    public static let typeIdentifier = "com.lfrledh.d.project"
    public static let quickFilename = "Quick Creations." + filenameExtension
}

/// Names for newly created records only. Existing names and legacy decoding remain unchanged.
/// Resolve once before opening a Store, because opening may recover unpublished records.
public struct ProjectCreationNames: Sendable, Equatable {
    public var initialDocument: String
    public var pitchCandidate: String
    public var candidate: String
    public var videoCandidate: String
    public var recoveredVideo: String
    public init() {
        initialDocument = "Image Exploration"
        pitchCandidate = "Pitch Analysis Candidate"
        candidate = "Candidate {number}"
        videoCandidate = "Video Candidate {number}"
        recoveredVideo = "Recovered Video Candidate"
    }
    @MainActor public init(text: (String, String) -> String) {
        initialDocument = text("project.creation.initialDocument", "Image Exploration")
        pitchCandidate = text("project.creation.pitchCandidate", "Pitch Analysis Candidate")
        candidate = text("project.creation.candidate", "Candidate {number}")
        videoCandidate = text("project.creation.videoCandidate", "Video Candidate {number}")
        recoveredVideo = text("project.creation.recoveredVideo", "Recovered Video Candidate")
    }
    public func candidateName(_ number: Int, video: Bool = false) -> String {
        (video ? videoCandidate : candidate).replacingOccurrences(of: "{number}", with: String(number))
    }
}

public enum JobState: String, Codable, Sendable, CaseIterable {
    case queued, preparing, generating, cancelling, releasing, saving
    case completed, cancelled, failed, interrupted

    public var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed, .interrupted: true
        default: false
        }
    }

    public var title: String {
        switch self {
        case .queued: "排队中"
        case .preparing: "准备模型"
        case .generating: "生成中"
        case .cancelling: "正在取消"
        case .releasing: "释放计算资源"
        case .saving: "保存作品"
        case .completed: "已完成"
        case .cancelled: "已取消"
        case .failed: "失败"
        case .interrupted: "已中断"
        }
    }
}

/// Roles describe ownership and purpose, independently of an image's display representation.
public enum AssetRole: String, Codable, Sendable {
    case original, result, preview, thumbnail
}

/// Unknown properties stay nil. A decoded preview must never redefine the original's metadata.
public struct MediaMetadata: Codable, Sendable, Equatable {
    public var width: Int?
    public var height: Int?
    public var bitDepth: Int?
    public var colorSpace: String?
    public var audio: AudioAssetMetadata?
    public var video: VideoAssetMetadata?
    public var imageContentSHA256: String?
    public var pitch: PitchAssetMetadata?

    public init(width: Int? = nil, height: Int? = nil, bitDepth: Int? = nil,
                colorSpace: String? = nil, audio: AudioAssetMetadata? = nil, video: VideoAssetMetadata? = nil,
                imageContentSHA256: String? = nil, pitch: PitchAssetMetadata? = nil) {
        self.width = width
        self.height = height
        self.bitDepth = bitDepth
        self.colorSpace = colorSpace
        self.audio = audio
        self.video = video
        self.imageContentSHA256 = imageContentSHA256
        self.pitch = pitch
    }

    private enum CodingKeys: String, CodingKey { case width, height, bitDepth, colorSpace, audio, video, imageContentSHA256, pitch }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        width = try values.decodeIfPresent(Int.self, forKey: .width)
        height = try values.decodeIfPresent(Int.self, forKey: .height)
        bitDepth = try values.decodeIfPresent(Int.self, forKey: .bitDepth)
        colorSpace = try values.decodeIfPresent(String.self, forKey: .colorSpace)
        audio = try values.decodeIfPresent(AudioAssetMetadata.self, forKey: .audio)
        video = try values.decodeIfPresent(VideoAssetMetadata.self, forKey: .video)
        imageContentSHA256 = try values.decodeIfPresent(String.self, forKey: .imageContentSHA256)
        pitch = try values.decodeIfPresent(PitchAssetMetadata.self, forKey: .pitch)
    }
}

public struct ProjectAsset: Codable, Sendable, Equatable, Identifiable {
    /// Typed display projection of the Store's admitted format; never parses UI text.
    public var workflowContentKind: WorkflowDataKind? { WorkflowMediaFormat.descriptor(mediaType)?.kind }
    public var id: UUID
    public var jobID: UUID?
    public var relativePath: String
    public var mediaType: String
    public var role: AssetRole
    public var createdAt: Date
    public var metadata: MediaMetadata
    public var name: String
    public var isFavorite: Bool
    public var note: String
    public var tags: [String]
    public var fileLocations: AssetFileLocations?

    public init(id: UUID = UUID(), jobID: UUID? = nil, relativePath: String,
                mediaType: String = "image/png", role: AssetRole = .result,
                createdAt: Date = Date(), metadata: MediaMetadata = .init(),
                name: String = "未命名作品", isFavorite: Bool = false, note: String = "",
                tags: [String] = [], fileLocations: AssetFileLocations? = nil) {
        self.id = id
        self.jobID = jobID
        self.relativePath = relativePath
        self.mediaType = mediaType
        self.role = role
        self.createdAt = createdAt
        self.metadata = metadata
        self.name = name
        self.isFavorite = isFavorite
        self.note = note
        self.tags = tags
        self.fileLocations = fileLocations
    }

    private enum CodingKeys: String, CodingKey {
        case id, jobID, relativePath, mediaType, role, createdAt, metadata, name, isFavorite, note, tags, fileLocations
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        jobID = try values.decodeIfPresent(UUID.self, forKey: .jobID)
        relativePath = try values.decode(String.self, forKey: .relativePath)
        mediaType = try values.decode(String.self, forKey: .mediaType)
        role = try values.decode(AssetRole.self, forKey: .role)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        metadata = try values.decode(MediaMetadata.self, forKey: .metadata)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? "未命名作品"
        isFavorite = try values.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        note = try values.decodeIfPresent(String.self, forKey: .note) ?? ""
        fileLocations = try values.decodeIfPresent(AssetFileLocations.self, forKey: .fileLocations)
        try fileLocations?.validate()
        if values.contains(.tags) {
            let decoded = try values.decode([String].self, forKey: .tags)
            let validated = try LibraryTags.validate(decoded)
            guard decoded.count == validated.count,
                  zip(decoded, validated).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .tags, in: values,
                    debugDescription: "Persisted asset tags are not in their validated form."
                )
            }
            tags = decoded
        } else {
            tags = []
        }
    }
}

public struct ProjectJob: Codable, Sendable, Equatable, Identifiable {
    public var imageReferenceAssetID: UUID?
    public var id: UUID
    public var documentID: UUID
    public var request: InferenceRequest
    public var createdAt: Date
    public var state: JobState
    public var error: String?
    public var errorCode: String?
    public var errorArguments: [String: String]?
    public var artifactIDs: [UUID]
    public var resultMetadata: [String: String]

    public init(id: UUID, documentID: UUID, request: InferenceRequest, createdAt: Date = Date(),
                state: JobState = .queued, error: String? = nil, errorCode: String? = nil, errorArguments: [String: String]? = nil,
                artifactIDs: [UUID] = [], resultMetadata: [String: String] = [:], imageReferenceAssetID: UUID? = nil) {
        self.imageReferenceAssetID = imageReferenceAssetID
        self.id = id
        self.documentID = documentID
        self.request = request
        self.createdAt = createdAt
        self.state = state
        self.error = error
        self.errorCode = errorCode
        self.errorArguments = errorArguments
        self.artifactIDs = artifactIDs
        self.resultMetadata = resultMetadata
    }
}

/// Editable text is preserved verbatim, including an incomplete seed. Admission validation
/// applies to a submitted InferenceRequest, not to the user's unfinished work.
public struct ProjectDraft: Codable, Sendable, Equatable {
    public var prompt: String
    public var randomSeed: Bool
    public var seedText: String
    public var imageSettings: ImageGenerationSettings
    public var referenceImageAssetID: UUID?

    public init(prompt: String = "", randomSeed: Bool = true, seedText: String = "0",
                imageSettings: ImageGenerationSettings = .legacy, referenceImageAssetID: UUID? = nil) {
        self.prompt = prompt
        self.randomSeed = randomSeed
        self.seedText = seedText
        self.imageSettings = imageSettings
        self.referenceImageAssetID = referenceImageAssetID
    }

    private enum CodingKeys: String, CodingKey { case prompt, randomSeed, seedText, imageSettings, referenceImageAssetID }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        prompt = try values.decode(String.self, forKey: .prompt)
        randomSeed = try values.decode(Bool.self, forKey: .randomSeed)
        seedText = try values.decode(String.self, forKey: .seedText)
        referenceImageAssetID = try values.decodeIfPresent(UUID.self, forKey: .referenceImageAssetID)
        // Only absence is legacy. Malformed or explicit null configuration is not a default.
        imageSettings = values.contains(.imageSettings)
            ? try values.decode(ImageGenerationSettings.self, forKey: .imageSettings) : .legacy
    }
}

public struct ProjectManifest: Codable, Sendable, Equatable, Identifiable {
    public static let currentSchemaVersion = 21
    public static let readableSchemaVersions = Set(1...12).union(16...currentSchemaVersion)
    // v9 and v10 were separate branches. The combined format starts at v11.
    var supportsImageReferences: Bool { schemaVersion == 9 || schemaVersion >= 11 }
    public var schemaVersion: Int
    /// Monotonic committed state version lets the UI discard a late, stale actor response.
    public var revision: UInt64
    public var id: UUID
    /// Physical working instance. Restores preserve logical content IDs and historical hashes.
    public var instanceID: UUID?
    public var effectiveInstanceID: UUID { instanceID ?? id }
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    public var documents: [ProjectDocument]
    public var activeDocumentID: UUID
    public var activeDocument: ProjectDocument? { documents.first { $0.id == activeDocumentID } }
    /// Compatibility for clients that edit only the active document. New operations capture
    /// a document ID before suspension and address that document explicitly.
    public var draft: ProjectDraft {
        get { activeDocument?.draft ?? .init() }
        set {
            if let index = documents.firstIndex(where: { $0.id == activeDocumentID }) {
                documents[index].draft = newValue
            }
        }
    }
    public var jobs: [ProjectJob]
    public var assets: [ProjectAsset]
    public var pendingAudioCaptures: [AudioCaptureReservation]
    public var workflowSnapshot: WorkflowSnapshotPointer?

    public init(schemaVersion: Int = Self.currentSchemaVersion, revision: UInt64 = 0, id: UUID = UUID(),
                name: String, createdAt: Date = Date(), updatedAt: Date = Date(), draft: ProjectDraft = .init(),
                jobs: [ProjectJob] = [], assets: [ProjectAsset] = [],
                documents: [ProjectDocument]? = nil, activeDocumentID: UUID? = nil,
                pendingAudioCaptures: [AudioCaptureReservation] = []) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.id = id
        self.instanceID = UUID()
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        let initialDocuments = documents ?? [ProjectDocument(name: "图像探索", draft: draft)]
        self.documents = initialDocuments.map { document in
            var result = document
            if schemaVersion == Self.currentSchemaVersion, result.kind == .text, result.textSources == nil {
                result.textSources = TextSourcesNotebook()
            }
            return result
        }
        self.activeDocumentID = activeDocumentID ?? initialDocuments.first?.id ?? UUID()
        self.jobs = jobs
        self.assets = assets
        self.pendingAudioCaptures = pendingAudioCaptures
        self.workflowSnapshot = nil
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, revision, id, instanceID, name, createdAt, updatedAt, draft, jobs, assets, documents, activeDocumentID,
             pendingAudioCaptures, workflowSnapshot
    }

    fileprivate struct ManifestKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
        init(stringValue: String) { self.stringValue = stringValue }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        // A top-level field we cannot reproduce would vanish at the next save.
        let keys = try decoder.container(keyedBy: ManifestKey.self)
        guard (schemaVersion == 1 || !values.contains(.draft)),
              keys.allKeys.allSatisfy({ CodingKeys(rawValue: $0.stringValue) != nil }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Unsupported project manifest field"))
        }
        if schemaVersion >= 7 {
            // Current-format omissions are corruption, not a request for legacy defaults.
            _ = try CurrentGenerationFields(from: decoder)
        }
        if schemaVersion >= 10 { _ = try CurrentTextSourcesFields(from: decoder) }
        revision = try values.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        id = try values.decode(UUID.self, forKey: .id)
        instanceID = try values.decodeIfPresent(UUID.self, forKey: .instanceID)
        name = try values.decode(String.self, forKey: .name)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        assets = try values.decode([ProjectAsset].self, forKey: .assets)
        pendingAudioCaptures = try values.decodeIfPresent([AudioCaptureReservation].self,
                                                          forKey: .pendingAudioCaptures) ?? []
        workflowSnapshot = try values.decodeIfPresent(WorkflowSnapshotPointer.self, forKey: .workflowSnapshot)
        if schemaVersion == 1 {
            // Stable across a crash after the backup but before publication. Object
            // categories have separate identity spaces; no existing ID is rewritten.
            let legacyDraft = try values.decodeIfPresent(ProjectDraft.self, forKey: .draft) ?? .init()
            documents = [ProjectDocument(id: id, name: "图像探索", draft: legacyDraft,
                                         selectedAssetID: assets.last(where: { $0.role == .result })?.id)]
            activeDocumentID = id
            let documentID = id
            jobs = try values.decode([LegacyProjectJob].self, forKey: .jobs).map { $0.migrated(documentID: documentID) }
        } else {
            documents = try values.decode([ProjectDocument].self, forKey: .documents)
            activeDocumentID = try values.decode(UUID.self, forKey: .activeDocumentID)
            jobs = try values.decode([ProjectJob].self, forKey: .jobs)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(revision, forKey: .revision)
        try values.encode(id, forKey: .id)
        try values.encodeIfPresent(instanceID, forKey: .instanceID)
        try values.encode(name, forKey: .name)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(updatedAt, forKey: .updatedAt)
        try values.encode(documents, forKey: .documents)
        try values.encode(activeDocumentID, forKey: .activeDocumentID)
        try values.encode(jobs, forKey: .jobs)
        try values.encode(assets, forKey: .assets)
        try values.encode(pendingAudioCaptures, forKey: .pendingAudioCaptures)
        try values.encodeIfPresent(workflowSnapshot, forKey: .workflowSnapshot)
    }
}

/// A named exploration owns editable settings and references candidates without copying media.
public enum ProjectDocumentKind: String, Codable, Sendable {
    case image, text, audio, video
}

public struct ProjectDocument: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var kind: ProjectDocumentKind
    public var draft: ProjectDraft
    public var textDraft: TextDraftDocument?
    public var textSources: TextSourcesNotebook?
    public var audioDraft: AudioDraftDocument?
    public var pitchAnalysis: PitchDocumentState?
    public var audioCreation: AudioCreationDraft?
    public var videoCreation: VideoCreationDraft?
    /// A reference for the creator, not an implicit image-to-image inference input.
    public var sourceAssetID: UUID?
    public var adoptedAssetID: UUID?
    public var selectedAssetID: UUID?

    public init(id: UUID = UUID(), name: String, kind: ProjectDocumentKind = .image,
                draft: ProjectDraft = .init(), textDraft: TextDraftDocument? = nil, textSources: TextSourcesNotebook? = nil,
                audioDraft: AudioDraftDocument? = nil, pitchAnalysis: PitchDocumentState? = nil,
                audioCreation: AudioCreationDraft? = nil,
                videoCreation: VideoCreationDraft? = nil,
                sourceAssetID: UUID? = nil, adoptedAssetID: UUID? = nil, selectedAssetID: UUID? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.draft = draft
        self.textDraft = textDraft
        self.textSources = textSources
        self.audioDraft = audioDraft
        self.pitchAnalysis = pitchAnalysis
        self.audioCreation = audioCreation
        self.videoCreation = videoCreation
        self.sourceAssetID = sourceAssetID
        self.adoptedAssetID = adoptedAssetID
        self.selectedAssetID = selectedAssetID
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, draft, textDraft, textSources, audioDraft, pitchAnalysis, audioCreation, videoCreation, sourceAssetID, adoptedAssetID, selectedAssetID
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let fields = try decoder.container(keyedBy: ProjectManifest.ManifestKey.self)
        guard fields.allKeys.count == values.allKeys.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Unsupported project document field"))
        }
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        // v2 records did not declare a kind and are image explorations.
        kind = try values.decodeIfPresent(ProjectDocumentKind.self, forKey: .kind) ?? .image
        draft = try values.decode(ProjectDraft.self, forKey: .draft)
        textDraft = try values.decodeIfPresent(TextDraftDocument.self, forKey: .textDraft)
        textSources = try values.decodeIfPresent(TextSourcesNotebook.self, forKey: .textSources)
        audioDraft = try values.decodeIfPresent(AudioDraftDocument.self, forKey: .audioDraft)
        pitchAnalysis = try values.decodeIfPresent(PitchDocumentState.self, forKey: .pitchAnalysis)
        audioCreation = try values.decodeIfPresent(AudioCreationDraft.self, forKey: .audioCreation)
        videoCreation = try values.decodeIfPresent(VideoCreationDraft.self, forKey: .videoCreation)
        sourceAssetID = try values.decodeIfPresent(UUID.self, forKey: .sourceAssetID)
        adoptedAssetID = try values.decodeIfPresent(UUID.self, forKey: .adoptedAssetID)
        selectedAssetID = try values.decodeIfPresent(UUID.self, forKey: .selectedAssetID)
    }
}

private struct LegacyProjectJob: Decodable {
    let id: UUID
    let request: InferenceRequest
    let createdAt: Date
    let state: JobState
    let error: String?
    let artifactIDs: [UUID]
    let resultMetadata: [String: String]

    func migrated(documentID: UUID) -> ProjectJob {
        ProjectJob(id: id, documentID: documentID, request: request, createdAt: createdAt,
                   state: state, error: error, artifactIDs: artifactIDs, resultMetadata: resultMetadata)
    }
}

public enum ProjectStoreError: Error, LocalizedError, Sendable, Equatable {
    case invalidProject(String, presentationCode: String? = nil, arguments: [String: String] = [:])
    case unsupportedSchema(Int)
    case unsafePath(String)
    case alreadyExists(String)
    case missingJob
    case missingAsset
    case missingDocument
    case invalidImage(String)
    case invalidTransition
    case externalModification
    case io(String, presentationCode: String? = nil, arguments: [String: String] = [:])

    public var errorDescription: String? {
        switch self {
        case .invalidProject(let reason, _, _): "无法读取这个项目：\(reason)"
        case .unsupportedSchema(let version): "此项目使用尚不支持的格式版本 \(version)，请使用兼容版本打开。"
        case .unsafePath(let path): "文件路径不安全或包含符号链接：\(path)"
        case .alreadyExists(let path): "目标已存在，未覆盖任何文件：\(path)"
        case .missingJob: "项目中找不到该任务。"
        case .missingAsset: "项目中找不到该作品。"
        case .missingDocument: "项目中找不到该探索文档。"
        case .invalidImage(let path): "图片无法完整解码，未登记为作品：\(path)"
        case .invalidTransition: "任务已经结束，不能重新改变其运行状态。"
        case .externalModification: "项目清单已被其他程序修改；现有文件已保留，请重新打开后检查。"
        case .io(let reason, _, _): "无法访问或保存项目文件：\(reason)。请检查磁盘连接、可用空间和访问权限。"
        }
    }
    var presentation: WorkflowIssue {
        switch self {
        case .invalidProject(_, let code, let arguments): return .init(localizedDescription, code: code ?? "project.failure.invalidProject", arguments: arguments)
        case .io(_, let code, let arguments): return .init(localizedDescription, code: code ?? "project.failure.io", arguments: arguments)
        case .unsupportedSchema(let version): return .init(localizedDescription, code: "project.failure.unsupportedSchema", arguments: ["version": String(version)])
        case .unsafePath(let path): return .init(localizedDescription, code: "project.failure.unsafePath", arguments: ["path": path])
        case .alreadyExists(let path): return .init(localizedDescription, code: "project.failure.alreadyExists", arguments: ["path": path])
        case .invalidImage(let path): return .init(localizedDescription, code: "project.failure.invalidImage", arguments: ["path": path])
        case .missingJob: return .init(localizedDescription, code: "project.failure.missingJob")
        case .missingAsset: return .init(localizedDescription, code: "project.failure.missingAsset")
        case .missingDocument: return .init(localizedDescription, code: "project.failure.missingDocument")
        case .invalidTransition: return .init(localizedDescription, code: "project.failure.invalidTransition")
        case .externalModification: return .init(localizedDescription, code: "files.error.projectChanged")
        }
    }

}


/// Only the versioned manifest determines whether legacy field defaults are legal.
private struct CurrentGenerationFields: Decodable {
    let documents: [Document]
    struct Document: Decodable {
        let draft: ImageFields
        private enum CodingKeys: String, CodingKey { case kind, draft, textDraft }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            draft = try c.decode(ImageFields.self, forKey: .draft)
            if try c.decode(String.self, forKey: .kind) == "text" {
                _ = try c.decode(TextFields.self, forKey: .textDraft)
            }
        }
    }
    struct ImageFields: Decodable { let imageSettings: ImageGenerationSettings }
    struct TextFields: Decodable { let generationSettings: TextGenerationSettings }
}


/// Only legacy project versions may omit the new authoritative text record.
private struct CurrentTextSourcesFields: Decodable {
    private enum Keys: String, CodingKey { case documents }
    private struct Document: Decodable {
        private enum Keys: String, CodingKey { case kind, textSources }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            if try c.decode(ProjectDocumentKind.self, forKey: .kind) == .text {
                _ = try c.decode(TextSourcesNotebook.self, forKey: .textSources)
            }
        }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        _ = try c.decode([Document].self, forKey: .documents)
    }
}
