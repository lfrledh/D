import DInference
import CryptoKit
import Darwin
import Foundation
import ImageIO
import zlib
import OSLog

#if DEBUG
/// Monotonic markers for one system open event. No file or project names are recorded.
public enum FinderOpenTiming {
    @TaskLocal public static var request: UUID?
    public static func record(_ stage: String, request id: UUID? = request) {
        guard let id else { return }
        NSLog("D_FINDER_OPEN request=%@ stage=%@ uptime_ns=%llu", id.uuidString, stage,
              DispatchTime.now().uptimeNanoseconds)
    }
}
#endif

/// Internal fault injection points exercise actual durable migration boundaries in CPU tests.
enum ProjectMigrationCheckpoint: Sendable, CaseIterable {
    case backupDurable, chatBackupStaged, beforePublication, manifestStaged, publicationDurable
}
enum ProjectExportCheckpoint: Sendable { case contentDurable(URL), published(URL) }

/// An in-memory writer's exact read baseline; never persisted or shared between controllers.
struct QuickCreationWriteToken: Sendable {
    fileprivate let storeID: UUID
    fileprivate let ownerID: UUID
    fileprivate let bytes: Data?
    let revision: UInt64
}

/// Owns durable project records and media. Its actor keeps file I/O off the UI executor.
/// The lock prevents two application sessions from silently replacing each other's manifest.
public actor ProjectStore {
    public nonisolated let rootURL: URL
    /// Retain the identity of the opened project even after its path is replaced.
    nonisolated let openedDirectoryIdentity: String?
    func confirmExportOwner() -> Bool {
        guard let openedDirectoryIdentity else { return false }
        return (try? WorkflowDirectoryIdentity.read(rootURL, descriptor: rootFD)) == openedDirectoryIdentity
    }
    public nonisolated var artifactDirectory: URL { rootURL.appendingPathComponent("Tasks", isDirectory: true) }
    private var isTemporaryChatStorage = false
    public func excludeFromBackupsForTemporaryChat() throws {
        guard manifest.assets.isEmpty, manifest.jobs.isEmpty, try readChatState().bytes == nil else { throw ProjectStoreError.invalidTransition }
        isTemporaryChatStorage = true
    }
    public static let manifestFilename = "project.json"
    public static let versionOneBackupFilename = "project.v1.backup.json"
    public static let versionTwoBackupFilename = "project.v2.backup.json"
    public static let versionThreeBackupFilename = "project.v3.backup.json"
    public static let versionFourBackupFilename = "project.v4.backup.json"
    public static let versionFiveBackupFilename = "project.v5.backup.json"
    public static let versionSixBackupFilename = "project.v6.backup.json"
    public static let versionSevenBackupFilename = "project.v7.backup.json"
    public static let versionEightBackupFilename = "project.v8.backup.json"
    public static let versionNineBackupFilename = "project.v9.backup.json"
    public static let versionTenBackupFilename = "project.v10.backup.json"
    public static let versionSeventeenBackupFilename = "project.v17.backup.json"
    public static let versionEighteenBackupFilename = "project.v18.backup.json"
    public static let versionNineteenBackupFilename = "project.v19.backup.json"
    private let rootFD: Int32
    private let lockFD: Int32
    private var manifest: ProjectManifest
    private let creationNames: ProjectCreationNames
    private var completionNames: [UUID: ProjectCreationNames] = [:]
    private var isClosed = false
    private let emptyWorkflowRevision = UUID()
    private var captureDirectories: [UUID: Int32] = [:]
    private var preparedImageReferences: [UUID: (assetID: UUID, reference: ImageReference)] = [:]
    // One already validated read, never an uncommitted candidate. Disk/manifest integrity
    // is still checked on every read; this only avoids repeating pure archive validation.
    private struct ValidatedWorkflowRead {
        let pointer: WorkflowSnapshotPointer
        let history: WorkflowHistory?
        let diskBytes: Data
        let bytes: Data
        let assets: [ProjectAsset]
        let archive: WorkflowArchive
    }
    private var validatedWorkflowRead: ValidatedWorkflowRead?
    // The recovery receipts are kept in the app's private cache, never read from a project.
    // A missing receipt forfeits cleanup rights. It cannot invalidate a saved work.
    fileprivate struct OwnedWorkflowSnapshot: Codable, Sendable, Equatable {
        let pointer: WorkflowSnapshotPointer
        let identity: AssetFileFingerprint
        let seed: Bool
    }
    private let archiveOwner = UUID()
    public struct HistoryArchive: Sendable {
        public let backup: ProjectBackupReceipt
        public let bytes: Int
        public var count: Int { targets.count }
        fileprivate let owner: UUID
        fileprivate let targets: [OwnedWorkflowSnapshot]
        fileprivate let plan: ProjectBackupPlan
        fileprivate let generation: WorkflowSnapshotPointer
        fileprivate let ledger: String
    }
    private let quickStoreID = UUID()
    private let quickLegacyOwnerID = UUID()
    private var quickLegacyWriteToken: QuickCreationWriteToken?
    private var quickPendingPublication: (ownerID: UUID, baseRevision: UInt64, baseBytes: Data?, bytes: Data, revision: UInt64)?
    private var unreadableChatEntry: ProjectFiles.ChatEntry?
    private var chatValidatedBytes: Data?
    private var chatLedger: ChatLedger?
    private var chatWriteBaselineInitialized = false
    private var chatPendingLedger: ChatLedger?
    private var chatPendingBytes: Data? { chatPendingLedger?.bytes }
    private var chatPendingBaseRevision: UInt64?
    private var pendingManifest: (bytes: Data, value: ProjectManifest)?

    private init(rootURL: URL, rootFD: Int32, lockFD: Int32, manifest: ProjectManifest, invalidatedPitchRuns: Set<UUID> = [], creationNames: ProjectCreationNames = .init(), completionNames: [UUID: ProjectCreationNames] = [:]) {
        self.rootURL = rootURL
        openedDirectoryIdentity = try? WorkflowDirectoryIdentity.read(rootURL, descriptor: rootFD)
        self.rootFD = rootFD
        self.lockFD = lockFD
        self.manifest = manifest
        self.creationNames = creationNames
        self.completionNames = completionNames
        self.invalidatedPitchRuns = invalidatedPitchRuns
    }

    deinit {
        for descriptor in captureDirectories.values { Darwin.close(descriptor) }
        if !isClosed {
            // A child may temporarily hold a pre-exec copy even with CLOEXEC. This
            // session owns the lock; descriptor lifetime alone is not its lifetime.
            try? ProjectFiles.unlock(lockFD)
            Darwin.close(lockFD); Darwin.close(rootFD)
        }
    }

    public static func create(at url: URL, name: String, creationNames: ProjectCreationNames = .init()) async throws -> ProjectStore {
        let root = try ProjectFiles.projectURL(url)
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectStoreError.invalidProject("项目名称不能为空。", presentationCode: "project.failure.projectNameEmpty")
        }
        let parent = try ProjectFiles.openDirectory(root.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        guard mkdirat(parent, root.lastPathComponent, 0o700) == 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists(root.path) }
            throw ProjectFiles.error()
        }
        let descriptor = openat(parent, root.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ProjectFiles.error() }
        do {
            let lock = try ProjectFiles.lock(in: descriptor)
            do {
                guard mkdirat(descriptor, "Tasks", 0o700) == 0 else { throw ProjectFiles.error() }
                guard mkdirat(descriptor, "Audio", 0o700) == 0 else { throw ProjectFiles.error() }
                let initial = ProjectManifest(name: name, documents: [ProjectDocument(name: creationNames.initialDocument)])
                try ProjectFiles.writeManifest(initial, in: descriptor, replacing: false)
                return ProjectStore(rootURL: root, rootFD: descriptor, lockFD: lock, manifest: initial, creationNames: creationNames)
            } catch {
                try? ProjectFiles.unlock(lock)
                Darwin.close(lock)
                throw error
            }
        } catch { Darwin.close(descriptor); throw error }
    }

    public static func open(at url: URL, creationNames: ProjectCreationNames = .init(),
                            expectedInstanceID: UUID? = nil) async throws -> ProjectStore {
        try await open(at: url, migrationCheckpoint: nil, creationNames: creationNames, expectedInstanceID: expectedInstanceID)
    }

    static func open(at url: URL, migrationCheckpoint: (@Sendable (ProjectMigrationCheckpoint) throws -> Void)?, creationNames: ProjectCreationNames = .init(), expectedInstanceID: UUID? = nil) async throws -> ProjectStore {
        let root = try ProjectFiles.projectURL(url)
        let descriptor = try ProjectFiles.openDirectory(root)
        var lock: Int32 = -1
        var transferred = false
        defer {
            if !transferred {
                if lock >= 0 {
                    // A descriptor copy can outlive this failed opener. Release our
                    // acquired lock explicitly, just as normal close/deinit do.
                    try? ProjectFiles.unlock(lock)
                    Darwin.close(lock)
                }
                Darwin.close(descriptor)
            }
        }
        try ChatTemporaryStorage.requireOrdinaryProject(in: descriptor)
        if let expectedInstanceID {
            // Reject a replaced package before even creating a lock file in it.
            // The locked read below is authoritative for migration and recovery.
            struct Identity: Decodable { let id: UUID; let instanceID: UUID? }
            let bytes = try ProjectStorageBudget.readManifest(in: descriptor)
            let identity = try JSONDecoder().decode(Identity.self, from: bytes)
            guard (identity.instanceID ?? identity.id) == expectedInstanceID else { throw ProjectStoreError.externalModification }
        }
        lock = try ProjectFiles.lock(in: descriptor)
        #if DEBUG
        FinderOpenTiming.record("target-lock-acquired")
        #endif
        let loaded = try loadAndMigrate(in: descriptor, migrationCheckpoint: migrationCheckpoint,
                                        expectedInstanceID: expectedInstanceID) {
            // A first open has no actor yet to check its location or lock.
            let current = try ProjectFiles.openDirectory(root)
            defer { Darwin.close(current) }
            var held = stat(), named = stat()
            guard fstat(descriptor, &held) == 0, fstat(current, &named) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino,
                  fstat(lock, &held) == 0, held.st_nlink == 1,
                  fstatat(descriptor, ".project.lock", &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino else {
                throw ProjectStoreError.externalModification
            }
        }
        let store = ProjectStore(rootURL: root, rootFD: descriptor, lockFD: lock, manifest: loaded, creationNames: creationNames)
        // Ownership of both descriptors has moved to the actor before recovery can throw.
        transferred = true
        let recovered = try await store.recoverOnOpen()
        #if DEBUG
        FinderOpenTiming.record("document-loaded")
        #endif
        return recovered
    }

    static func loadAndMigrate(in descriptor: Int32,
                               migrationCheckpoint: (@Sendable (ProjectMigrationCheckpoint) throws -> Void)?,
                               expectedInstanceID: UUID? = nil, restoringAs: UUID? = nil,
                               verifyLocation: () throws -> Void = {}) throws -> ProjectManifest {
        var entry = stat()
        if fstatat(descriptor, manifestFilename, &entry, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
            throw ProjectStoreError.invalidProject("Missing project.json", presentationCode: "project.failure.projectManifestMissingFieldsOrCorrupt")
        }
        let identity = try ProjectFiles.regularFingerprint(manifestFilename, in: descriptor)
        let data = try ProjectStorageBudget.readManifest(in: descriptor)
        struct Header: Decodable { let schemaVersion: Int }
        let decoder = JSONDecoder()
        let header: Header
        do { header = try decoder.decode(Header.self, from: data) }
        catch { throw ProjectStoreError.invalidProject("项目清单不是有效的 JSON。", presentationCode: "project.failure.projectManifestInvalidJSON") }
        guard ProjectManifest.readableSchemaVersions.contains(header.schemaVersion) else {
            throw ProjectStoreError.unsupportedSchema(header.schemaVersion)
        }
        var loaded: ProjectManifest
        do { loaded = try decoder.decode(ProjectManifest.self, from: data) }
        catch { throw ProjectStoreError.invalidProject("项目清单缺少必要字段或已经损坏。", presentationCode: "project.failure.projectManifestMissingFieldsOrCorrupt") }
        if let expectedInstanceID, loaded.effectiveInstanceID != expectedInstanceID {
            throw ProjectStoreError.externalModification
        }
        let tasks = try ProjectFiles.openRelativeDirectory("Tasks", in: descriptor)
        Darwin.close(tasks)
        if let restoringAs {
            for asset in loaded.assets where asset.fileLocations != nil {
                throw ProjectStoreError.invalidProject("备份含有外部授权位置；不能当作独立恢复。\(asset.name)", presentationCode: "project.failure.backupExternalLocation", arguments: ["name": String(describing: asset.name)])
            }
            loaded.instanceID = restoringAs
        }
        if loaded.schemaVersion != ProjectManifest.currentSchemaVersion {
            return try ProjectFiles.migrate(loaded, original: data, identity: identity, in: descriptor,
                                            checkpoint: migrationCheckpoint, verifyLocation: verifyLocation)
        }
        try ProjectFiles.validate(loaded)
        if restoringAs != nil {
            try ProjectFiles.writeManifest(loaded, in: descriptor, replacing: true)
        }
        return loaded
    }

    public func snapshot() -> ProjectManifest { manifest }

    /// Copies one immutable original into project ownership before attaching it.
    public func importImageReference(at source: URL, name: String, documentID: UUID) throws -> ProjectManifest {
        try checkLocation()
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .image, source.isFileURL,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectStoreError.invalidProject("请选择图像文档和本地参考 PNG。", presentationCode: "project.failure.imageDocumentAndReferenceRequired")
        }
        let parent = try ProjectFiles.openDirectory(source.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let data = try ProjectFiles.read(relative: source.lastPathComponent, in: parent, limit: 64 * 1024 * 1024)
        let pixels = try ImageReferencePixels.decodePNG(data)
        let id = UUID()
        let root = try ProjectFiles.openOrCreateDirectory("Images", in: rootFD)
        defer { Darwin.close(root) }
        guard mkdirat(root, id.uuidString, 0o700) == 0 else { throw ProjectFiles.error() }
        let directory = try ProjectFiles.openRelativeDirectory(id.uuidString, in: root)
        defer { Darwin.close(directory) }
        try ProjectFiles.publish(in: directory, name: "original.png", replacing: false) { fd in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
        guard fsync(root) == 0 else { throw ProjectFiles.error() }
        var candidate = manifest
        candidate.assets.append(ProjectAsset(id: id, relativePath: "Images/\(id.uuidString)/original.png",
            role: .original, metadata: .init(width: pixels.width, height: pixels.height,
                                           imageContentSHA256: pixels.sourceSHA256), name: name))
        clearDetachedReferenceSelection(in: &candidate, index: index)
        candidate.documents[index].draft.referenceImageAssetID = id
        try commit(candidate)
        return manifest
    }

    public func setImageReference(_ assetID: UUID?, documentID: UUID) throws -> ProjectManifest {
        try checkLocation()
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .image else { throw ProjectStoreError.missingAsset }
        var candidate = manifest
        clearDetachedReferenceSelection(in: &candidate, index: index)
        if let assetID {
            let (assetIndex, pixels) = try imageReferencePixels(assetID)
            candidate.assets[assetIndex].metadata.imageContentSHA256 = pixels.sourceSHA256
        }
        candidate.documents[index].draft.referenceImageAssetID = assetID
        try commit(candidate)
        return manifest
    }

    private func imageReferencePixels(_ assetID: UUID) throws -> (Int, ImageReferencePixels) {
        guard let index = manifest.assets.firstIndex(where: { $0.id == assetID }),
              manifest.assets[index].mediaType == "image/png" else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        let bytes = try readAssetData(asset, limit: 64 * 1024 * 1024)
        let pixels = try ImageReferencePixels.decode(bytes, mediaType: asset.mediaType)
        if let expected = asset.metadata.imageContentSHA256, pixels.sourceSHA256 != expected {
            throw ProjectStoreError.externalModification
        }
        return (index, pixels)
    }

    private func clearDetachedReferenceSelection(in candidate: inout ProjectManifest, index: Int) {
        let document = candidate.documents[index]
        if let selected = document.selectedAssetID, selected == document.draft.referenceImageAssetID,
           selected != document.sourceAssetID,
           !candidate.jobs.contains(where: { $0.documentID == document.id && $0.artifactIDs.contains(selected) }) {
            candidate.documents[index].selectedAssetID = nil
        }
    }

    /// One request owns one derivative. Never replace a previous job's input.
    public func prepareImageReference(assetID: UUID, runID: UUID) throws -> ImageReference {
        try checkLocation()
        let (index, pixels) = try imageReferencePixels(assetID)
        guard manifest.assets[index].metadata.imageContentSHA256 == pixels.sourceSHA256 else {
            throw ProjectStoreError.invalidProject("请重新显式选择参考图，再生成。", presentationCode: "project.failure.reselectReferenceBeforeGenerating")
        }
        let inputs = try ProjectFiles.openOrCreateDirectory("ImageInputs", in: rootFD)
        defer { Darwin.close(inputs) }
        guard mkdirat(inputs, runID.uuidString, 0o700) == 0 else { throw ProjectFiles.error() }
        let directory = try ProjectFiles.openRelativeDirectory(runID.uuidString, in: inputs)
        defer { Darwin.close(directory) }
        try ProjectFiles.publish(in: directory, name: "reference.rgb", replacing: false) { fd in
            try pixels.rgb.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
        guard fsync(inputs) == 0 else { throw ProjectFiles.error() }
        let reference = ImageReference(url: rootURL.appendingPathComponent("ImageInputs/\(runID.uuidString)/reference.rgb"),
            sha256: SHA256.hash(data: pixels.rgb).map { String(format: "%02x", $0) }.joined(),
            byteCount: UInt64(pixels.rgb.count), width: pixels.width, height: pixels.height)
        preparedImageReferences[runID] = (assetID, reference)
        return reference
    }

    /// Preflight and preparation read the same pinned project asset. The Quick
    /// chip can reuse an auto-fit plan to present either switch position.
    public func inspectWorkflowImageReference(_ reference: WorkflowAssetReference,
                                              autoFit: Bool, quick: Bool) throws -> ImageReferenceFit {
        try checkLocation()
        let (bytes, mediaType) = try workflowImageReferenceData(reference)
        return try ImageReferencePixels.inspect(bytes, mediaType: mediaType, autoFit: autoFit, quick: quick)
    }

    func preflightWorkflowImageReferences(_ references: [WorkflowAssetReference],
                                         autoFit: Bool, quick: Bool) throws {
        try checkLocation()
        for reference in references {
            _ = try inspectWorkflowImageReference(reference, autoFit: autoFit, quick: quick)
        }
    }

    /// Workflow lists retain their order and source identities.
    public func prepareWorkflowImageReferences(_ references: [WorkflowAssetReference], runID: UUID) throws -> [ImageReference] {
        try prepareWorkflowImageReferences(references, runID: runID, autoFit: false, quick: false).inputs
    }

    func prepareWorkflowImageReferences(_ references: [WorkflowAssetReference], runID: UUID,
                                        autoFit: Bool, quick: Bool) throws -> (inputs: [ImageReference], fits: [ImageReferenceFit]) {
        try checkLocation()
        guard !references.isEmpty else { return ([], []) }
        // Re-read and verify each pinned version after model resolution. No
        // run directory is created until every image has decoded successfully.
        let prepared = try references.map { reference in
            let (bytes, mediaType) = try workflowImageReferenceData(reference)
            return try ImageReferencePixels.prepare(bytes, mediaType: mediaType, autoFit: autoFit, quick: quick)
        }
        try Task.checkCancellation()
        let inputs = try ProjectFiles.openOrCreateDirectory("ImageInputs", in: rootFD)
        defer { Darwin.close(inputs) }
        let runName = runID.uuidString
        guard mkdirat(inputs, runName, 0o700) == 0 else { throw ProjectFiles.error() }
        let directory = try ProjectFiles.openRelativeDirectory(runName, in: inputs)
        defer { Darwin.close(directory) }
        var published: [(name: String, device: dev_t, inode: ino_t)] = []
        var keep = false
        defer {
            if !keep {
                // Only clean the directory created by this call and the exact
                // files it published. An unexpected replacement stays in place.
                for entry in published {
                    var current = stat()
                    if fstatat(directory, entry.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                       current.st_dev == entry.device, current.st_ino == entry.inode {
                        _ = unlinkat(directory, entry.name, 0)
                    }
                }
                var opened = stat(), current = stat()
                if fstat(directory, &opened) == 0, fstatat(inputs, runName, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   opened.st_dev == current.st_dev, opened.st_ino == current.st_ino {
                    _ = unlinkat(inputs, runName, AT_REMOVEDIR)
                }
            }
        }
        var result: [ImageReference] = []
        for (index, value) in prepared.enumerated() {
            try Task.checkCancellation()
            let name = "reference-\(index).rgb"
            var written = stat()
            try ProjectFiles.publish(in: directory, name: name, replacing: false, afterRename: {
                published.append((name, written.st_dev, written.st_ino))
            }) { fd in
                try value.pixels.rgb.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                guard fstat(fd, &written) == 0 else { throw ProjectFiles.error() }
            }
            result.append(ImageReference(url: rootURL.appendingPathComponent("ImageInputs/\(runName)/\(name)"),
                sha256: Self.workflowHash(value.pixels.rgb),
                byteCount: UInt64(value.pixels.rgb.count), width: value.pixels.width, height: value.pixels.height))
        }
        guard fsync(inputs) == 0 else { throw ProjectFiles.error() }
        keep = true
        return (result, prepared.map(\.fit))
    }

    private func workflowImageReferenceData(_ reference: WorkflowAssetReference) throws -> (Data, String) {
        guard reference.kind == .image else {
            throw ProjectStoreError.invalidProject("参考列表需要图像资产。", presentationCode: "project.failure.referenceListRequiresImages")
        }
        let asset = try workflowVersionAsset(reference)
        let bytes: Data
        do {
            bytes = try readAssetData(asset, limit: ImageReferencePixels.maximumInputBytes, cancellable: true)
        } catch let error as ProjectStoreError {
            switch error.presentation.code {
            case "project.failure.fileExceedsSafeReadLimit", "project.failure.assetSizeUnreadableOrOverBudget",
                 "project.failure.assetGrewDuringRead":
                throw ImageReferencePixelsError.inputTooLarge
            default: throw error
            }
        }
        try verifyWorkflowDigest(bytes, reference: reference)
        return (bytes, asset.mediaType)
    }

    public func saveDraft(_ draft: ProjectDraft, documentID: UUID? = nil) throws -> ProjectManifest {
        let index = try documentIndex(documentID ?? manifest.activeDocumentID)
        guard manifest.documents[index].kind == .image else {
            throw ProjectStoreError.invalidProject("文字文档不能保存图像创作条件。", presentationCode: "project.failure.textDocumentCannotSaveImageSettings")
        }
        guard manifest.documents[index].draft != draft else { return manifest }
        var candidate = manifest
        candidate.documents[index].draft = draft
        try commit(candidate)
        return manifest
    }

    public func createDocument(name: String, draft: ProjectDraft = .init(), sourceAssetID: UUID? = nil) throws -> ProjectManifest {
        try checkLocation()
        if let sourceAssetID, !manifest.assets.contains(where: { $0.id == sourceAssetID }) {
            throw ProjectStoreError.missingAsset
        }
        let document = ProjectDocument(name: name, draft: draft, sourceAssetID: sourceAssetID,
                                       selectedAssetID: sourceAssetID)
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func createTextDocument(name: String = "新文稿", text: String = "") throws -> ProjectManifest {
        try checkLocation()
        let textDraft = try TextDraftDocument(text: text)
        let document = ProjectDocument(id: textDraft.id, name: name, kind: .text, textDraft: textDraft, textSources: .init())
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func createAudioCreation(name: String = "声音创作",
                                    sourceAssetID: UUID? = nil) throws -> ProjectManifest {
        try checkLocation()
        if let sourceAssetID {
            guard let source = manifest.assets.first(where: { $0.id == sourceAssetID }),
                  source.metadata.audio != nil else { throw ProjectStoreError.missingAsset }
        }
        let draft = AudioCreationDraft(operation: sourceAssetID == nil ? .generate : .variation)
        let document = ProjectDocument(name: name, kind: .audio, audioCreation: draft,
                                       sourceAssetID: sourceAssetID)
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func createVideoCreation(name: String = "视频创作") throws -> ProjectManifest {
        try checkLocation()
        let document = ProjectDocument(name: name, kind: .video, videoCreation: .init())
        var candidate = manifest
        candidate.documents.append(document)
        candidate.activeDocumentID = document.id
        try commit(candidate)
        return manifest
    }

    public func saveVideoCreation(_ draft: VideoCreationDraft, documentID: UUID,
                                  expectedRevision: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .video,
              let current = manifest.documents[index].videoCreation,
              manifest.documents[index].audioDraft == nil else {
            throw ProjectStoreError.invalidProject("视频创作稿与文档不匹配。", presentationCode: "project.failure.videoDraftDocumentMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        guard current.rejectedAssetIDs == draft.rejectedAssetIDs else {
            throw ProjectStoreError.invalidProject("候选拒绝状态必须通过独立操作修改。", presentationCode: "project.failure.candidateRejectionRequiresSeparateAction")
        }
        if current == draft { return manifest }
        guard current.revision != draft.revision else {
            throw ProjectStoreError.invalidProject("视频创作内容已改变，修订编号不能重复。", presentationCode: "project.failure.videoDraftRevisionReused")
        }
        var candidate = manifest
        candidate.documents[index].videoCreation = draft
        try commit(candidate)
        return manifest
    }

    public func saveAudioCreation(_ draft: AudioCreationDraft, documentID: UUID,
                                  expectedRevision: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let current = manifest.documents[index].audioCreation,
              manifest.documents[index].audioDraft == nil else {
            throw ProjectStoreError.invalidProject("声音创作稿与文档不匹配。", presentationCode: "project.failure.audioCreationDraftDocumentMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        guard current.rejectedAssetIDs == draft.rejectedAssetIDs else {
            throw ProjectStoreError.invalidProject("候选拒绝状态必须通过独立操作修改。", presentationCode: "project.failure.candidateRejectionRequiresSeparateAction")
        }
        if current == draft { return manifest }
        guard current.revision != draft.revision else {
            throw ProjectStoreError.invalidProject("声音创作内容已改变，修订编号不能重复。", presentationCode: "project.failure.audioCreationDraftRevisionReused")
        }
        var candidate = manifest
        candidate.documents[index].audioCreation = draft
        try commit(candidate)
        return manifest
    }

    private var invalidatedPitchRuns: Set<UUID> = []
    private var preparedPitchInputs: [UUID: PitchAnalysisRequest] = [:]

    /// Own the original snapshot before converting it; no shared editor URL crosses execution.
    public func preparePitchInput(documentID: UUID, runID: UUID) throws -> PitchAnalysisRequest {
        let inspected = try inspectAudio(documentID: documentID)
        let draft = inspected.document
        let range = draft.selectedClipID.flatMap { id in draft.clips.first { $0.id == id }?.range }
            ?? AudioFrameRange(startFrame: 0, endFrame: inspected.metadata.format.frameCount)
        let source = PitchSourceIdentity(assetID: draft.assetID, documentID: documentID,
            documentRevision: draft.revision, contentSHA256: inspected.metadata.contentSHA256,
            sampleRate: inspected.metadata.format.sampleRate, frameCount: inspected.metadata.format.frameCount,
            startFrame: range.startFrame, endFrame: range.endFrame)
        try source.validate()
        let parent = try ProjectFiles.openOrCreateDirectory("PitchInputs", in: rootFD)
        defer { Darwin.close(parent) }
        let name = runID.uuidString
        guard mkdirat(parent, name, 0o700) == 0 else { throw ProjectStoreError.alreadyExists("PitchInputs/" + name) }
        let directory = try ProjectFiles.openRelativeDirectory(name, in: parent)
        defer { Darwin.close(directory) }
        let leaf = "source." + inspected.metadata.format.container.rawValue
        try ProjectFiles.publish(in: directory, name: leaf, replacing: false) { output in
            try AudioMediaInspector.withOriginalSource(at: inspected.url) { input, count in
                try AudioMediaInspector.copyOriginal(from: input, byteCount: count, to: output)
            }
        }
        let location = rootURL.appendingPathComponent("PitchInputs/" + name)
        let data = try PitchInputPreparer.prepare(at: location.appendingPathComponent(leaf), source: source)
        try ProjectFiles.publish(in: directory, name: "input.f32", replacing: false) { output in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) }
        }
        let request = PitchAnalysisRequest(source: source, inputURL: location.appendingPathComponent("input.f32"),
            inputSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), sampleCount: data.count / 4)
        try request.validate()
        // Re-read the registered original and manifest after conversion. Stale source is never admitted.
        let current = try inspectAudio(documentID: documentID)
        guard current.document == draft, current.metadata == inspected.metadata else { throw ProjectStoreError.externalModification }
        preparedPitchInputs[runID] = request
        return request
    }

    /// Workflow analysis binds an immutable asset version, not a visible audio draft.
    /// documentID carries the graph identity; revision zero denotes the frozen published source.
    /// The complete UUID asset version remains in workflow input and parent records.
    public func prepareWorkflowPitchInput(_ reference: WorkflowAssetReference, graphID: UUID,
                                          runID: UUID, range: AudioFrameRange? = nil) throws -> PitchAnalysisRequest {
        try preparePublishedPitchInput(reference, ownerID: graphID, runID: runID, range: range)
    }

    /// Quick creation has no hidden graph. Its persisted, frozen attempt owns the
    /// input snapshot; a visible draft or a different attempt cannot authorize it.
    func prepareQuickPitchInput(_ reference: WorkflowAssetReference, runID: UUID,
                                expectedNode: WorkflowNode, expectedInputs: [String: WorkflowValue]) throws -> PitchAnalysisRequest {
        let state = try readQuickCreationState().state
        guard let run = state.runs.first(where: { $0.id == runID }), run.status == .running,
              run.draft.node == expectedNode, run.draft.inputs == expectedInputs,
              expectedNode.operationID == "d.music.pitch",
              expectedInputs["input"]?.asset == reference else {
            throw ProjectStoreError.externalModification
        }
        // The attempt UUID is the Quick source scope, not a fabricated workflow.
        // Original asset version, full bytes and post-conversion identity remain checked.
        return try preparePublishedPitchInput(reference, ownerID: runID, runID: runID, range: nil)
    }

    private func preparePublishedPitchInput(_ reference: WorkflowAssetReference, ownerID: UUID,
                                            runID: UUID, range: AudioFrameRange?) throws -> PitchAnalysisRequest {
        let (url, asset) = try workflowMedia(reference)
        guard reference.kind == .audio, let audio = asset.metadata.audio else { throw WorkflowIssue("需要已发布的原声音频。", code: "project.failure.publishedOriginalAudioRequired") }
        let inspection = try AudioMediaInspector.inspect(at: url)
        try ProjectFiles.requireRegisteredAudio(inspection, matches: audio)
        let selected = range ?? .init(startFrame: 0, endFrame: audio.format.frameCount)
        let source = PitchSourceIdentity(assetID: reference.assetID, documentID: ownerID, documentRevision: 0,
            contentSHA256: reference.sha256, sampleRate: audio.format.sampleRate, frameCount: audio.format.frameCount,
            startFrame: selected.startFrame, endFrame: selected.endFrame)
        try source.validate()
        let parent = try ProjectFiles.openOrCreateDirectory("PitchInputs", in: rootFD)
        defer { Darwin.close(parent) }
        let name = runID.uuidString
        guard mkdirat(parent, name, 0o700) == 0 else { throw ProjectStoreError.alreadyExists("PitchInputs/" + name) }
        let directory = try ProjectFiles.openRelativeDirectory(name, in: parent)
        defer { Darwin.close(directory) }
        let leaf = "source." + audio.format.container.rawValue
        let original = try workflowData(reference)
        try ProjectFiles.publish(in: directory, name: leaf, replacing: false) { fd in
            try original.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
        let location = rootURL.appendingPathComponent("PitchInputs/" + name)
        let data = try PitchInputPreparer.prepare(at: location.appendingPathComponent(leaf), source: source)
        try ProjectFiles.publish(in: directory, name: "input.f32", replacing: false) { output in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) }
        }
        _ = try workflowData(reference)
        let request = PitchAnalysisRequest(source: source, inputURL: location.appendingPathComponent("input.f32"),
            inputSHA256: Self.workflowHash(data), sampleCount: data.count / 4)
        try request.validate()
        return request
    }

    public func readPitchAnalysis(assetID: UUID) throws -> PitchAnalysisResult {
        guard let asset = manifest.assets.first(where: { $0.id == assetID }), let metadata = asset.metadata.pitch,
              let jobID = asset.jobID, let job = manifest.jobs.first(where: { $0.id == jobID }),
              case .pitch(let request) = job.request.input else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        let data = try readAssetData(asset, limit: PitchAnalysisResult.maximumJSONBytes)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == metadata.contentSHA256 else {
            throw ProjectStoreError.externalModification
        }
        let result = try PitchResultFile.decode(data)
        try Self.validatePitchResult(result, request: request, runID: jobID)
        return result
    }

    public func decidePitchAnalysis(assetID: UUID, documentID: UUID, accept: Bool) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard let asset = manifest.assets.first(where: { $0.id == assetID }), let jobID = asset.jobID,
              let job = manifest.jobs.first(where: { $0.id == jobID }), job.documentID == documentID,
              job.state == .completed, let draft = manifest.documents[index].audioDraft else {
            throw ProjectStoreError.missingAsset
        }
        var state = manifest.documents[index].pitchAnalysis ?? PitchDocumentState()
        guard state.selectedAssetID == assetID, !state.acceptedAssetIDs.contains(assetID),
              !state.rejectedAssetIDs.contains(assetID) else { throw ProjectStoreError.invalidTransition }
        if accept {
            let result = try readPitchAnalysis(assetID: assetID)
            guard !state.expiredAssetIDs.contains(assetID) else { throw ProjectStoreError.invalidTransition }
            guard result.source.documentRevision == draft.revision, result.source.assetID == draft.assetID else {
                throw ProjectStoreError.invalidProject("原声备注或片段已改变，请重新识别；原件和历史结果已保留。", presentationCode: "project.failure.originalAudioNotesOrClipsChanged")
            }
            let original = try inspectAudio(documentID: documentID)
            guard original.metadata.contentSHA256 == result.source.contentSHA256,
                  original.metadata.format.sampleRate == result.source.sampleRate,
                  original.metadata.format.frameCount == result.source.frameCount else { throw ProjectStoreError.externalModification }
            state.acceptedAssetIDs.append(assetID)
        } else {
            state.rejectedAssetIDs.append(assetID)
            state.selectedAssetID = state.acceptedAssetIDs.last
        }
        var next = manifest; next.documents[index].pitchAnalysis = state
        try commit(next)
        return manifest
    }

    /// A navigation boundary invalidates pending interpretation, while preserving its evidence.
    public func invalidatePitchCandidates(documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        for job in manifest.jobs where job.documentID == documentID && !job.state.isTerminal {
            if case .pitch = job.request.input { invalidatedPitchRuns.insert(job.id) }
        }
        guard var state = manifest.documents[index].pitchAnalysis, let id = state.selectedAssetID,
              !state.acceptedAssetIDs.contains(id), !state.expiredAssetIDs.contains(id) else { return manifest }
        state.expiredAssetIDs.append(id)
        var next = manifest; next.documents[index].pitchAnalysis = state
        try commit(next)
        return manifest
    }

    public func exportPitchAnalysis(assetID: UUID, to destination: URL) throws {
        let result = try readPitchAnalysis(assetID: assetID)
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        struct Export: Encodable {
            let schemaVersion: Int
            let result: PitchAnalysisResult
            let interpretationVersion: String
            let notes: [PitchNote]
            let sourceNotes: [PitchSourceNote]
            let sourceRole: String
            let meaning: String
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let value = Export(schemaVersion: 1, result: result, interpretationVersion: PitchInterpretation.version,
            notes: try PitchInterpretation(result: result).notes,
            sourceNotes: try PitchSourceNote.map(result), sourceRole: "original-human-or-imported-audio; machine-analysis",
            meaning: "Analysis of original source audio; approximate free-time notes, no beat/velocity inference.")
        let data = try encoder.encode(value)
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil, validate: { url in
            guard try Data(contentsOf: url) == data else { throw ProjectStoreError.externalModification }
        }) { output in try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) } }
    }

    /// Export a retained interpretation; the original recording and analysis stay authoritative.
    public func exportPitchMIDI(assetID: UUID, documentID: UUID, to destination: URL) throws {
        try exportPitchMIDI(assetID: assetID, documentID: documentID, to: destination, checkpoint: nil)
    }

    func exportPitchMIDI(assetID: UUID, documentID: UUID, to destination: URL,
                         checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        try publishPitchDerivative(assetID: assetID, documentID: documentID, to: destination,
                                   checkpoint: checkpoint, encode: PitchMIDIFile.encode(result:))
    }

    /// An ordinary synthetic note preview, never a reconstruction of the singer's voice.
    public func exportPitchNotePreview(assetID: UUID, documentID: UUID, to destination: URL) throws {
        try exportPitchNotePreview(assetID: assetID, documentID: documentID, to: destination, checkpoint: nil)
    }

    func exportPitchNotePreview(assetID: UUID, documentID: UUID, to destination: URL,
                                checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        try publishPitchDerivative(assetID: assetID, documentID: documentID, to: destination,
                                   checkpoint: checkpoint, encode: PitchNotePreview.encodeWAV(result:))
    }

    private func currentAcceptedPitch(assetID: UUID, documentID: UUID, checkCancellation: Bool = true) throws -> PitchAnalysisResult {
        if checkCancellation { try Task.checkCancellation() }
        try checkLocation()
        try verifyUnchangedManifest()
        let index = try documentIndex(documentID)
        guard let state = manifest.documents[index].pitchAnalysis,
              state.acceptedAssetIDs.contains(assetID), !state.rejectedAssetIDs.contains(assetID),
              !state.expiredAssetIDs.contains(assetID),
              let asset = manifest.assets.first(where: { $0.id == assetID }),
              let job = manifest.jobs.first(where: { $0.id == asset.jobID }),
              job.documentID == documentID, job.state == .completed else {
            throw ProjectStoreError.invalidProject("请先保留当前原声的有效音高结果，再导出音符。", presentationCode: "project.failure.validPitchResultRequiredForNoteExport")
        }
        let result = try readPitchAnalysis(assetID: assetID)
        guard manifest.documents[index].kind == .audio,
              let draft = manifest.documents[index].audioDraft, draft.id == documentID,
              let original = manifest.assets.first(where: { $0.id == draft.assetID }),
              original.role == .original, original.jobID == nil, let metadata = original.metadata.audio,
              result.source.documentID == documentID,
              result.source.assetID == draft.assetID,
              result.source.documentRevision == draft.revision,
              result.source.contentSHA256 == metadata.contentSHA256,
              result.source.sampleRate == metadata.format.sampleRate,
              result.source.frameCount == metadata.format.frameCount else {
            throw ProjectStoreError.invalidProject("原声或片段已改变，请重新识别并保留结果；历史结果仍保留。", presentationCode: "project.failure.originalAudioOrClipChanged")
        }
        // An exact hash of the bounded, registered original proves its admitted format is
        // unchanged. No decoder or cancellation-aware media inspector is needed here.
        // In particular, cancellation cannot skip this finite cleanup verification.
        let digest = try AudioMediaInspector.withOriginalSource(at: rootURL.appendingPathComponent(original.relativePath)) { descriptor, byteCount in
            var hasher = SHA256(), offset = 0
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while offset < byteCount {
                let count = pread(descriptor, &buffer, min(buffer.count, byteCount - offset), off_t(offset))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw ProjectStoreError.externalModification }
                buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
                offset += count
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        guard digest == metadata.contentSHA256 else { throw ProjectStoreError.externalModification }
        if checkCancellation { try Task.checkCancellation() }
        return result
    }

    private func publishPitchDerivative(assetID: UUID, documentID: UUID, to destination: URL,
                                         checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?,
                                         encode: (PitchAnalysisResult) throws -> Data) throws {
        let result = try currentAcceptedPitch(assetID: assetID, documentID: documentID)
        do {
            guard destination.isFileURL, destination.path.hasPrefix("/"),
                  destination.standardizedFileURL.path == destination.path,
                  !destination.lastPathComponent.isEmpty else { throw ProjectStoreError.unsafePath(destination.path) }
            let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
            defer { Darwin.close(parent) }
            try requireExternalPitchExportParent(parent)
            let data = try encode(result)
            var temporaryIdentity: (device: dev_t, inode: ino_t)?
            try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint, validate: { url in
                try Task.checkCancellation()
                _ = try self.currentAcceptedPitch(assetID: assetID, documentID: documentID)
                let directory = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
                defer { Darwin.close(directory) }
                var before = stat(), after = stat()
                guard fstatat(directory, url.lastPathComponent, &before, AT_SYMLINK_NOFOLLOW) == 0,
                      before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
                      before.st_size == data.count else { throw ProjectStoreError.externalModification }
                if let identity = temporaryIdentity {
                    guard before.st_dev == identity.device, before.st_ino == identity.inode else {
                        throw ProjectStoreError.externalModification
                    }
                } else { temporaryIdentity = (before.st_dev, before.st_ino) }
                guard try ProjectFiles.read(relative: url.lastPathComponent, in: directory, limit: data.count) == data,
                      fstatat(directory, url.lastPathComponent, &after, AT_SYMLINK_NOFOLLOW) == 0,
                      after.st_mode & S_IFMT == S_IFREG, after.st_nlink == 1,
                      after.st_dev == before.st_dev, after.st_ino == before.st_ino,
                      after.st_size == before.st_size else { throw ProjectStoreError.externalModification }
                try self.requireExternalPitchExportParent(parent)
            }) { output in
                try Task.checkCancellation()
                try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: output) }
            }
        } catch {
            let publicationError = error
            do { _ = try currentAcceptedPitch(assetID: assetID, documentID: documentID, checkCancellation: false) }
            catch {
                throw ProjectStoreError.io("导出失败（\(publicationError)）；来源复核失败（\(error)）。若文件已经发布则保留，原件不会被回滚。", presentationCode: "project.failure.exportAndSourceVerificationFailed", arguments: WorkflowIssue.causeArguments(for: publicationError).merging(WorkflowIssue.causeArguments(for: error, name: "additionalCause")) { _, value in value })
            }
            throw publicationError
        }
        // Check the source even if cancellation arrived just after publication. Neither path
        // deletes a delivered file; a source failure is reported before a late cancellation.
        do { _ = try currentAcceptedPitch(assetID: assetID, documentID: documentID, checkCancellation: false) }
        catch { throw ProjectStoreError.io("导出文件已保留；来源复核失败（\(error)）。请检查项目。", presentationCode: "project.failure.exportRetainedSourceVerificationFailed", arguments: WorkflowIssue.causeArguments(for: error)) }
        try Task.checkCancellation()
    }

    /// Compare directory identities, including on case-insensitive volumes. A textual prefix
    /// would allow another spelling of the project directory to receive unregistered files.
    private func requireExternalPitchExportParent(_ parent: Int32) throws {
        try Self.requireExternalParent(parent, outside: rootFD)
    }

    nonisolated static func requireExternalParent(_ parent: Int32, outside rootFD: Int32) throws {
        var current = dup(parent)
        guard current >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(current) }
        var root = stat()
        guard fstat(rootFD, &root) == 0 else { throw ProjectFiles.error() }
        while true {
            var here = stat()
            guard fstat(current, &here) == 0 else { throw ProjectFiles.error() }
            guard here.st_dev != root.st_dev || here.st_ino != root.st_ino else {
                throw ProjectStoreError.invalidProject("请选择项目包之外的导出位置；项目中的原件和记录不会被改写。", presentationCode: "project.failure.exportOutsideProjectRequired")
            }
            let ancestor = openat(current, "..", O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard ancestor >= 0 else { throw ProjectFiles.error() }
            var above = stat()
            guard fstat(ancestor, &above) == 0 else { Darwin.close(ancestor); throw ProjectFiles.error() }
            if here.st_dev == above.st_dev && here.st_ino == above.st_ino { Darwin.close(ancestor); return }
            Darwin.close(current); current = ancestor
        }
    }

    private static func validatePitchResult(_ result: PitchAnalysisResult, request: PitchAnalysisRequest, runID: UUID) throws {
        try result.validate()
        guard result.runID == runID, result.source == request.source,
              result.inputSHA256 == request.inputSHA256, result.sampleCount == request.sampleCount else {
            throw ProjectStoreError.invalidProject("音高结果与冻结的原声、区间或任务不一致。", presentationCode: "project.failure.pitchResultFrozenInputMismatch")
        }
    }

    private func audioInspectionPolicy(for asset: ProjectAsset) throws -> AudioInspectionPolicy {
        if asset.relativePath.hasPrefix("WorkflowAssets/"), asset.role == .result {
            let archive = try editableWorkflow()
            if let record = archive.assets.first(where: { $0.reference.assetID == asset.id }),
               let request = record.request, case .audio(let audio) = request.input, audio.ace != nil {
                _ = try ProjectFiles.expectedWorkflowAudioFrames(audio, details: record.metadata)
                return .aceGenerated
            }
        }
        return try ProjectFiles.inspectionPolicy(for: asset, jobs: manifest.jobs)
    }

    public func prepareAudioCreationSource(assetID: UUID, runID: UUID) throws -> AudioSourceReference {
        guard let asset = manifest.assets.first(where: { $0.id == assetID }),
              let registered = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        let policy = try audioInspectionPolicy(for: asset)
        let sourceURL = try assetURL(for: asset)
        let sourceInspection = try AudioMediaInspector.inspect(at: sourceURL, policy: policy)
        try ProjectFiles.requireRegisteredAudio(sourceInspection, matches: registered)
        try ProjectFiles.validateCreationSource(sourceInspection.format)

        let inputRoot = try ProjectFiles.openOrCreateDirectory("AudioInputs", in: rootFD)
        defer { Darwin.close(inputRoot) }
        let runName = runID.uuidString
        guard mkdirat(inputRoot, runName, 0o700) == 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists("AudioInputs/\(runName)") }
            throw ProjectFiles.error()
        }
        guard fsync(inputRoot) == 0 else { throw ProjectFiles.error() }
        let runDirectory = try ProjectFiles.openRelativeDirectory(runName, in: inputRoot)
        defer { Darwin.close(runDirectory) }
        let destination = openat(runDirectory, "source.wav",
                                 O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard destination >= 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists("AudioInputs/\(runName)/source.wav") }
            throw ProjectFiles.error()
        }
        do {
            try AudioMediaInspector.withOriginalSource(at: sourceURL, policy: policy) { source, byteCount in
                try AudioMediaInspector.copyOriginal(from: source, byteCount: byteCount, to: destination)
            }
            guard fsync(destination) == 0 else { throw ProjectFiles.error() }
            Darwin.close(destination)
        } catch {
            Darwin.close(destination)
            throw error
        }
        guard fsync(runDirectory) == 0 else { throw ProjectFiles.error() }

        let frozenURL = rootURL.appendingPathComponent("AudioInputs/\(runName)/source.wav")
        let frozen = try AudioMediaInspector.inspect(at: frozenURL, policy: policy)
        try ProjectFiles.requireRegisteredAudio(frozen, matches: registered)
        try ProjectFiles.validateCreationSource(frozen.format)
        let finalSource = try AudioMediaInspector.inspect(at: sourceURL, policy: policy)
        try ProjectFiles.requireRegisteredAudio(finalSource, matches: registered)
        return AudioSourceReference(url: frozenURL, sha256: frozen.contentSHA256,
                                    frameCount: frozen.format.frameCount,
                                    sampleRate: Int(frozen.format.sampleRate),
                                    channels: frozen.format.channelCount)
    }

    public func saveTextDraft(_ draft: TextDraftDocument, documentID: UUID,
                              expectedRevision: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .text,
              let current = manifest.documents[index].textDraft,
              current.id == documentID,
              draft.id == documentID else {
            throw ProjectStoreError.invalidProject("文字稿与文字文档编号不匹配。", presentationCode: "project.failure.textDraftDocumentIDMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        try TextDraftDocument.validate(draft.text)
        let bytesChanged = !current.text.utf8.elementsEqual(draft.text.utf8)
        if !bytesChanged, draft.generationSettings == current.generationSettings,
           draft.revision == current.revision { return manifest }
        guard draft.revision != current.revision else {
            throw ProjectStoreError.invalidProject("文字内容已改变，修订编号不能重复。", presentationCode: "project.failure.textDraftRevisionReused")
        }
        var candidate = manifest
        candidate.documents[index].textDraft = draft
        try commit(candidate)
        return manifest
    }

    /// Compare both authorities and publish the optional accepted answer with its record in one transaction.
    public func saveTextSources(_ notebook: TextSourcesNotebook, documentID: UUID,
                                expectedRevision: UUID, expectedDocumentRevision: UUID,
                                replacingText: TextDraftDocument? = nil) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .text,
              let current = manifest.documents[index].textSources,
              let draft = manifest.documents[index].textDraft else {
            throw ProjectStoreError.invalidProject("文字资料记录与文档不匹配。", presentationCode: "project.failure.textSourcesDocumentMismatch")
        }
        guard current.revision == expectedRevision, draft.revision == expectedDocumentRevision else {
            throw ProjectStoreError.externalModification
        }
        try TextSourcesArchive.validate(notebook)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let changed = try encoder.encode(current) != encoder.encode(notebook)
        if changed && current.revision == notebook.revision {
            throw ProjectStoreError.invalidProject("资料记录改变时必须更新修订编号。", presentationCode: "project.failure.textSourcesRevisionRequired")
        }
        if let replacingText {
            guard replacingText.id == documentID, replacingText.revision != draft.revision else {
                throw ProjectStoreError.invalidProject("采用或撤销回答必须产生本稿的新正文修订。", presentationCode: "project.failure.answerAdoptionRequiresBodyRevision")
            }
            try TextDraftDocument.validate(replacingText.text)
        }
        guard changed || replacingText != nil else { return manifest }
        var candidate = manifest
        candidate.documents[index].textSources = notebook
        if let replacingText { candidate.documents[index].textDraft = replacingText }
        try commit(candidate)
        return manifest
    }

    public func selectDocument(id: UUID) throws -> ProjectManifest {
        _ = try documentIndex(id)
        guard manifest.activeDocumentID != id else { return manifest }
        var candidate = manifest
        candidate.activeDocumentID = id
        try commit(candidate)
        return manifest
    }

    public func renameDocument(id: UUID, name: String) throws -> ProjectManifest {
        let index = try documentIndex(id)
        guard manifest.documents[index].name != name else { return manifest }
        var candidate = manifest
        candidate.documents[index].name = name
        try commit(candidate)
        return manifest
    }

    public func setSelectedAsset(_ id: UUID?, documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        let document = manifest.documents[index]
        guard document.kind == .image || document.audioCreation != nil || document.videoCreation != nil else {
            throw ProjectStoreError.invalidProject("该文档不能选择候选作品。", presentationCode: "project.failure.documentCannotSelectCandidates")
        }
        guard document.selectedAssetID != id else { return manifest }
        var candidate = manifest
        candidate.documents[index].selectedAssetID = id
        try commit(candidate)
        return manifest
    }

    /// Adoption is an explicit creative choice. Generating, selecting, favoriting or recovering
    /// a candidate never silently replaces the document's adopted result.
    public func adoptAsset(id: UUID?, documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        let document = manifest.documents[index]
        guard document.kind == .image || document.audioCreation != nil || document.videoCreation != nil else {
            throw ProjectStoreError.invalidProject("该文档不能采用候选作品。", presentationCode: "project.failure.documentCannotAdoptCandidates")
        }
        guard document.adoptedAssetID != id else { return manifest }
        var candidate = manifest
        candidate.documents[index].adoptedAssetID = id
        try commit(candidate)
        return manifest
    }

    public func setAudioCandidateRejected(id: UUID, rejected: Bool,
                                          documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard var draft = manifest.documents[index].audioCreation,
              let asset = manifest.assets.first(where: { $0.id == id }),
              asset.role == .result, let jobID = asset.jobID,
              manifest.jobs.first(where: { $0.id == jobID })?.documentID == documentID else {
            throw ProjectStoreError.invalidProject("候选不属于该声音创作文档。", presentationCode: "project.failure.candidateAudioCreationDocumentMismatch")
        }
        let contains = draft.rejectedAssetIDs.contains(id)
        guard contains != rejected else { return manifest }
        if rejected { draft.rejectedAssetIDs.append(id) }
        else { draft.rejectedAssetIDs.removeAll { $0 == id } }
        draft.revision = UUID()
        var candidate = manifest
        candidate.documents[index].audioCreation = draft
        if rejected, candidate.documents[index].selectedAssetID == id {
            candidate.documents[index].selectedAssetID = nil
        }
        if rejected, candidate.documents[index].adoptedAssetID == id {
            candidate.documents[index].adoptedAssetID = nil
        }
        try commit(candidate)
        return manifest
    }

    public func setVideoCandidateRejected(id: UUID, rejected: Bool,
                                          documentID: UUID) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard var draft = manifest.documents[index].videoCreation,
              let asset = manifest.assets.first(where: { $0.id == id }),
              asset.role == .result, let jobID = asset.jobID,
              manifest.jobs.first(where: { $0.id == jobID })?.documentID == documentID else {
            throw ProjectStoreError.invalidProject("候选不属于该视频创作文档。", presentationCode: "project.failure.candidateVideoCreationDocumentMismatch")
        }
        let contains = draft.rejectedAssetIDs.contains(id)
        guard contains != rejected else { return manifest }
        if rejected { draft.rejectedAssetIDs.append(id) }
        else { draft.rejectedAssetIDs.removeAll { $0 == id } }
        draft.revision = UUID()
        var candidate = manifest
        candidate.documents[index].videoCreation = draft
        if rejected, candidate.documents[index].selectedAssetID == id {
            candidate.documents[index].selectedAssetID = nil
        }
        if rejected, candidate.documents[index].adoptedAssetID == id {
            candidate.documents[index].adoptedAssetID = nil
        }
        try commit(candidate)
        return manifest
    }

    public func updateAsset(id: UUID, name: String? = nil, note: String? = nil, isFavorite: Bool? = nil,
                            tags: [String]? = nil, expected: ProjectAssetEditBaseline? = nil) throws -> ProjectManifest {
        try checkLocation(); try verifyUnchangedManifest()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.missingAsset }
        let current = manifest.assets[index]
        if let expected {
            guard expected.projectID == manifest.id, expected.instanceID == manifest.effectiveInstanceID, expected.assetID == id,
                  name == nil || current.name.utf8.elementsEqual(expected.name.utf8),
                  note == nil || current.note.utf8.elementsEqual(expected.note.utf8),
                  isFavorite == nil || current.isFavorite == expected.favorite else {
                throw WorkflowIssue("作品注释已改变。草稿保留，请重新打开比较后保存。 / Asset annotations changed; draft retained.", code: "project.failure.assetAnnotationsChanged")
            }
        }
        var candidate = manifest
        var tagBytesChanged = name.map { !current.name.utf8.elementsEqual($0.utf8) } ?? false
        tagBytesChanged = tagBytesChanged || (note.map { !current.note.utf8.elementsEqual($0.utf8) } ?? false)
        if let name { candidate.assets[index].name = name }
        if let note { candidate.assets[index].note = note }
        if let isFavorite { candidate.assets[index].isFavorite = isFavorite }
        if let tags {
            let validated = try LibraryTags.validate(tags)
            let persisted = manifest.assets[index].tags
            tagBytesChanged = tagBytesChanged || persisted.count != validated.count ||
                !zip(persisted, validated).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
            candidate.assets[index].tags = validated
        }
        if candidate != manifest || tagBytesChanged { try commit(candidate) }
        return manifest
    }

    private func documentIndex(_ id: UUID) throws -> Int {
        guard !isClosed else { throw ProjectStoreError.io("项目会话已关闭，请重新打开项目", presentationCode: "project.failure.projectSessionClosed") }
        guard let index = manifest.documents.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.missingDocument }
        return index
    }

    /// Recognize the same directory after a Finder move without trusting its displayed name
    /// or a copied manifest UUID. The caller must hold access to the newly selected location.
    public func matchesLocation(_ url: URL) throws -> Bool {
        guard !isClosed else { throw ProjectStoreError.io("项目会话已关闭，请重新打开项目", presentationCode: "project.failure.projectSessionClosed") }
        let directory = try ProjectFiles.openDirectory(ProjectFiles.projectURL(url))
        defer { Darwin.close(directory) }
        return try sameDirectory(directory)
    }

    /// Transfers a drained session to the same physical directory at its new authorized URL.
    /// An arbitrary project copy cannot take over the lock or unsaved terminal result records.
    public func relocated(to url: URL) throws -> ProjectStore {
        guard !isClosed else { throw ProjectStoreError.io("项目会话已关闭，请重新打开项目", presentationCode: "project.failure.projectSessionClosed") }
        let location = try ProjectFiles.projectURL(url)
        let directory = try ProjectFiles.openDirectory(location)
        var transferred = false
        defer { if !transferred { Darwin.close(directory) } }
        guard try sameDirectory(directory) else {
            throw ProjectStoreError.invalidProject("所选目录不是当前项目的移动后位置，请选择原项目。", presentationCode: "project.failure.relocatedProjectMismatch")
        }
        try verifyUnchangedManifest()
        guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
        let lock = fcntl(lockFD, F_DUPFD_CLOEXEC, 0)
        guard lock >= 0 else { throw ProjectFiles.error() }
        let replacement = ProjectStore(rootURL: location, rootFD: directory, lockFD: lock, manifest: manifest,
                                       invalidatedPitchRuns: invalidatedPitchRuns, creationNames: creationNames, completionNames: completionNames)
        transferred = true
        Darwin.close(lockFD)
        Darwin.close(rootFD)
        isClosed = true
        validatedWorkflowRead = nil
        return replacement
    }

    /// The captured document must be the result of a successful host save. Later
    /// draft edits cannot replace this immutable admission snapshot.
    public func enqueue(request: InferenceRequest, documentID: UUID? = nil,
                        capturedVideoDocument: ProjectDocument? = nil,
                        capturedImageReferenceAssetID: UUID? = nil) throws -> ProjectManifest {
        try request.validate()
        let index = try documentIndex(documentID ?? manifest.activeDocumentID)
        let document = manifest.documents[index]
        switch request.input {
        case .singing:
            throw ProjectStoreError.invalidTransition
        case .pitch(let pitch):
            guard document.kind == .audio, let draft = document.audioDraft,
                  preparedPitchInputs[request.id] == pitch, pitch.source.documentID == document.id,
                  draft.revision == pitch.source.documentRevision, draft.assetID == pitch.source.assetID else {
                throw ProjectStoreError.invalidProject("音高任务没有当前原声的冻结输入。", presentationCode: "project.failure.pitchJobMissingFrozenInput")
            }
            if let selected = document.pitchAnalysis?.selectedAssetID,
               document.pitchAnalysis?.acceptedAssetIDs.contains(selected) != true {
                throw ProjectStoreError.invalidProject("请先保留或拒绝当前音高候选。", presentationCode: "project.failure.pitchCandidateDecisionRequired")
            }
            _ = try inspectAudio(documentID: document.id)
        case .video(let video):
            let captured = capturedVideoDocument ?? document
            guard document.kind == .video, captured.kind == .video, captured.id == document.id,
                  let draft = captured.videoCreation, try draft.makeRequest() == video,
                  try draft.selectedMemoryBudgetBytes() == request.memoryBudgetBytes else {
                throw ProjectStoreError.invalidProject("视频请求与保存的创作条件或预算不一致。", presentationCode: "project.failure.videoRequestSavedSettingsMismatch")
            }
        case .image(let image):
            guard document.kind == .image else {
                throw ProjectStoreError.invalidProject("只有图像文档能创建图像任务。", presentationCode: "project.failure.imageDocumentRequiredForImageJob")
            }
            if image.referenceImage != nil || image.executionProfile == ImageExecutionCapability.referenceKlein4B.profile {
                try ImageExecutionCapability.scalableKlein4B.validate(image)
            }
            if let reference = image.referenceImage {
                guard let sourceID = capturedImageReferenceAssetID,
                      let prepared = preparedImageReferences[request.id],
                      prepared.assetID == sourceID, prepared.reference == reference,
                      let source = manifest.assets.first(where: { $0.id == sourceID }),
                      source.mediaType == "image/png", source.metadata.imageContentSHA256 != nil,
                      reference.url == rootURL.appendingPathComponent("ImageInputs/\(request.id.uuidString)/reference.rgb") else {
                    throw ProjectStoreError.invalidProject("参考任务缺少已冻结的项目来源。", presentationCode: "project.failure.referenceJobMissingFrozenSource")
                }
                let bytes = try ProjectFiles.read(relative: "ImageInputs/\(request.id.uuidString)/reference.rgb", in: rootFD,
                                                  limit: Int(reference.byteCount))
                guard bytes.count == reference.byteCount,
                      SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == reference.sha256 else {
                    throw ProjectStoreError.externalModification
                }
            } else if capturedImageReferenceAssetID != nil {
                throw ProjectStoreError.invalidProject("不能忽略已指定的参考图。", presentationCode: "project.failure.specifiedReferenceCannotBeIgnored")
            }
        case .audio(let audio):
            guard document.kind == .audio, let draft = document.audioCreation,
                  document.audioDraft == nil else {
                throw ProjectStoreError.invalidProject("只有声音创作文档能创建音频任务。", presentationCode: "project.failure.audioCreationDocumentRequiredForAudioJob")
            }
            try ProjectFiles.validateCurrentAudioProfile(audio)
            if let sourceID = document.sourceAssetID {
                guard let asset = manifest.assets.first(where: { $0.id == sourceID }),
                      let metadata = asset.metadata.audio, let source = audio.source else {
                    throw ProjectStoreError.invalidProject("声音创作来源不存在或请求未携带来源快照。", presentationCode: "project.failure.audioCreationSourceOrSnapshotMissing")
                }
                let expectedURL = rootURL.appendingPathComponent(
                    "AudioInputs/\(request.id.uuidString)/source.wav")
                guard source.url.path == expectedURL.path,
                      source.url.standardizedFileURL == expectedURL.standardizedFileURL else {
                    throw ProjectStoreError.unsafePath(source.url.path)
                }
                let policy = try audioInspectionPolicy(for: asset)
                let inspection = try AudioMediaInspector.inspect(at: expectedURL, policy: policy)
                try ProjectFiles.requireRegisteredAudio(inspection, matches: metadata)
                try ProjectFiles.validateCreationSource(inspection.format)
                guard source.sha256 == inspection.contentSHA256,
                      source.frameCount == inspection.format.frameCount,
                      source.sampleRate == Int(inspection.format.sampleRate),
                      source.channels == inspection.format.channelCount else {
                    throw ProjectStoreError.externalModification
                }
            } else if audio.source != nil {
                throw ProjectStoreError.invalidProject("无来源的声音创作文档不能提交参考音频。", presentationCode: "project.failure.sourceFreeAudioCannotSubmitReference")
            }
            guard try draft.makeRequest(source: audio.source) == audio else {
                throw ProjectStoreError.invalidProject("音频请求与当前声音创作条件不一致。", presentationCode: "project.failure.audioRequestSettingsMismatch")
            }
        case .text:
            throw ProjectStoreError.invalidProject("文字任务不由项目作品队列持久化。", presentationCode: "project.failure.textJobNotPersistedInMediaQueue")
        }
        guard !manifest.jobs.contains(where: { $0.id == request.id }) else {
            throw ProjectStoreError.invalidProject("任务编号重复。", presentationCode: "project.failure.duplicateJobID")
        }
        var candidate = manifest
        candidate.jobs.append(ProjectJob(id: request.id, documentID: manifest.documents[index].id, request: request,
                                        imageReferenceAssetID: capturedImageReferenceAssetID))
        try commit(candidate)
        preparedImageReferences.removeValue(forKey: request.id)
        return manifest
    }

    public func updateJob(id: UUID, state: JobState, error: String? = nil, errorCode: String? = nil, errorArguments: [String: String]? = nil) throws -> ProjectManifest {
        guard let index = manifest.jobs.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.missingJob }
        let current = manifest.jobs[index]
        guard !current.state.isTerminal || current.state == state else { throw ProjectStoreError.invalidTransition }
        guard current.state != state || current.error != error || current.errorCode != errorCode || current.errorArguments != errorArguments else { return manifest }
        var candidate = manifest
        candidate.jobs[index].state = state
        candidate.jobs[index].error = error
        candidate.jobs[index].errorCode = errorCode
        candidate.jobs[index].errorArguments = errorArguments
        try commit(candidate)
        return manifest
    }

    /// Only an authoritative runtime completion may make a task completed. Every PNG is decoded
    /// and the complete candidate manifest is durable before the caller receives success.
    public func complete(id: UUID, result: InferenceResult, names: ProjectCreationNames? = nil) async throws -> ProjectManifest {
        guard let completingJob = manifest.jobs.first(where: { $0.id == id }) else { throw ProjectStoreError.missingJob }
        guard !completingJob.state.isTerminal else { throw ProjectStoreError.invalidTransition }
        // A retry uses the first name choice, even if the UI language changes while saving.
        let names = completionNames[id] ?? names ?? creationNames
        completionNames[id] = names
        if let job = manifest.jobs.first(where: { $0.id == id }), case .video(let request) = job.request.input {
            return try await completeVideo(job: job, request: request, result: result, names: names)
        }
        guard let index = manifest.jobs.firstIndex(where: { $0.id == id }) else { throw ProjectStoreError.missingJob }
        guard !manifest.jobs[index].state.isTerminal else { throw ProjectStoreError.invalidTransition }
        try checkLocation()
        var candidate = manifest
        switch candidate.jobs[index].request.input {
        case .singing: throw ProjectStoreError.invalidTransition
        case .video: throw ProjectStoreError.invalidTransition
        case .pitch(let request):
            guard result.artifacts.count == 1, let artifact = result.artifacts.first,
                  artifact.mediaType == PitchAnalysisResult.mediaType else { throw ProjectStoreError.invalidTransition }
            let expected = "Tasks/\(id.uuidString)/pitch.json"
            guard artifact.url == rootURL.appendingPathComponent(expected) else { throw ProjectStoreError.unsafePath(artifact.url.path) }
            let data = try ProjectFiles.read(relative: expected, in: rootFD, limit: PitchAnalysisResult.maximumJSONBytes)
            let analysis = try PitchResultFile.decode(data)
            try Self.validatePitchResult(analysis, request: request, runID: id)
            guard !candidate.assets.contains(where: { $0.relativePath == expected }) else { throw ProjectStoreError.invalidTransition }
            let metadata = PitchAssetMetadata(contentSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                                               source: analysis.source)
            let asset = ProjectAsset(jobID: id, relativePath: expected, mediaType: PitchAnalysisResult.mediaType,
                                     metadata: .init(pitch: metadata), name: names.pitchCandidate)
            candidate.assets.append(asset); candidate.jobs[index].artifactIDs.append(asset.id)
            if let documentIndex = candidate.documents.firstIndex(where: { $0.id == analysis.source.documentID }) {
                var state = candidate.documents[documentIndex].pitchAnalysis ?? PitchDocumentState()
                state.selectedAssetID = asset.id
                if invalidatedPitchRuns.contains(id) { state.expiredAssetIDs.append(asset.id) }
                candidate.documents[documentIndex].pitchAnalysis = state
            }
        case .image:
            guard !result.artifacts.isEmpty else { throw ProjectStoreError.invalidProject("生成任务没有交付图片。", presentationCode: "project.failure.generationJobMissingImage") }
            for artifact in result.artifacts {
                guard artifact.mediaType == "image/png" else {
                    throw ProjectStoreError.invalidProject("当前图像任务只登记 PNG 生成结果。", presentationCode: "project.failure.imageJobRequiresPNGResults")
                }
                let relative = try ProjectFiles.relativeArtifact(artifact.url, root: rootURL, jobID: id)
                guard !candidate.assets.contains(where: { $0.relativePath == relative }) else {
                    throw ProjectStoreError.invalidProject("图片已登记，不能重复引用。", presentationCode: "project.failure.imageAlreadyRegistered")
                }
                let metadata = try readPNG(relative: relative, job: candidate.jobs[index])
                let asset = ProjectAsset(jobID: id, relativePath: relative, metadata: metadata,
                                         name: names.candidateName(candidate.assets.count + 1))
                candidate.assets.append(asset)
                candidate.jobs[index].artifactIDs.append(asset.id)
            }
        case .audio(let audio):
            guard result.artifacts.count == 1, let artifact = result.artifacts.first,
                  artifact.mediaType == "audio/wav" else {
                throw ProjectStoreError.invalidProject("音频任务必须交付唯一 WAV 结果。", presentationCode: "project.failure.audioJobRequiresSingleWAV")
            }
            let relative = try ProjectFiles.relativeAudioArtifact(artifact.url, root: rootURL, jobID: id)
            guard !candidate.assets.contains(where: { $0.relativePath == relative }) else {
                throw ProjectStoreError.invalidProject("音频结果已登记，不能重复引用。", presentationCode: "project.failure.audioResultAlreadyRegistered")
            }
            let inspection = try AudioMediaInspector.inspect(at: artifact.url, policy: .generated)
            let expectedFrames = try ProjectFiles.expectedAudioFrames(audio)
            guard inspection.format.container == .wav, inspection.format.sampleRate == Double(audio.outputSampleRate),
                  inspection.format.channelCount == 2, inspection.format.floatingPoint,
                  inspection.format.bitDepth == 32, inspection.format.frameCount == expectedFrames else {
                throw AudioMediaError.invalidMedia("生成音频格式或帧数与固定请求不一致", presentationCode: "media.audio.invalidMedia.generatedAudioMismatch")
            }
            let metadata = AudioAssetMetadata(format: inspection.format,
                                              contentSHA256: inspection.contentSHA256,
                                              origin: .modelGenerated)
            let asset = ProjectAsset(jobID: id, relativePath: relative, mediaType: "audio/wav",
                                     role: .result, metadata: .init(audio: metadata),
                                     name: names.candidateName(candidate.assets.count + 1))
            candidate.assets.append(asset)
            candidate.jobs[index].artifactIDs.append(asset.id)
        case .text:
            throw ProjectStoreError.invalidProject("文字任务不产生项目媒体作品。", presentationCode: "project.failure.textJobHasNoProjectMediaOutput")
        }
        candidate.jobs[index].state = .completed
        candidate.jobs[index].error = nil
        candidate.jobs[index].errorCode = nil
        candidate.jobs[index].errorArguments = nil
        candidate.jobs[index].resultMetadata = result.metadata
        try commit(candidate)
        completionNames.removeValue(forKey: id)
        return manifest
    }

    private func completeVideo(job: ProjectJob, request: VideoRequest,
                               result: InferenceResult, names: ProjectCreationNames) async throws -> ProjectManifest {
        guard !job.state.isTerminal, result.artifacts.count == 1,
              let artifact = result.artifacts.first, artifact.mediaType == "video/mp4" else {
            throw ProjectStoreError.invalidProject("视频任务必须交付唯一 MP4 结果且尚未结束。", presentationCode: "project.failure.videoJobRequiresSingleMP4BeforeCompletion")
        }
        try checkLocation()
        let relative = try ProjectFiles.relativeVideoArtifact(artifact.url, root: rootURL, jobID: job.id)
        let metadata = try await VideoMediaInspector.inspect(at: artifact.url, expected: request)
        try checkLocation()
        // Other documents/drafts may change while inspection awaits; the original job
        // must still be the same nonterminal job. Build from the latest manifest.
        guard let index = manifest.jobs.firstIndex(where: { $0.id == job.id }),
              manifest.jobs[index].request == job.request, !manifest.jobs[index].state.isTerminal,
              !manifest.assets.contains(where: { $0.relativePath == relative }) else {
            throw ProjectStoreError.invalidTransition
        }
        var candidate = manifest
        let asset = ProjectAsset(jobID: job.id, relativePath: relative, mediaType: "video/mp4",
            metadata: .init(width: metadata.width, height: metadata.height, video: metadata),
            name: names.candidateName(candidate.assets.count + 1, video: true))
        candidate.assets.append(asset)
        candidate.jobs[index].artifactIDs = [asset.id]
        candidate.jobs[index].state = .completed
        candidate.jobs[index].error = nil
        candidate.jobs[index].errorCode = nil
        candidate.jobs[index].errorArguments = nil
        var record = result.metadata
        for key in ["recordPath", "mediaRecordPath"] {
            if let path = record[key] {
                let root = artifact.url.deletingLastPathComponent().path + "/"
                guard path.hasPrefix(root), !path.dropFirst(root.count).split(separator: "/").contains("..") else {
                    throw ProjectStoreError.unsafePath(path)
                }
                record[key] = String(path.dropFirst(rootURL.path.count + 1))
            }
        }
        candidate.jobs[index].resultMetadata = record
        try commit(candidate)
        completionNames.removeValue(forKey: job.id)
        return manifest
    }

    public func inspectVideoAsset(id: UUID) async throws -> URL {
        guard let asset = manifest.assets.first(where: { $0.id == id }), let metadata = asset.metadata.video,
              let job = manifest.jobs.first(where: { $0.id == asset.jobID }),
              case .video(let request) = job.request.input else { throw ProjectStoreError.missingAsset }
        let url = try assetURL(for: asset)
        let actual = try await VideoMediaInspector.inspect(at: url, expected: request)
        guard actual == metadata else { throw ProjectStoreError.externalModification }
        _ = try assetURL(for: asset)
        return url
    }

    /// Reconcile only published PNGs in a recorded task's precisely named private directory.
    /// Never starts inference, deletes media, follows a symlink, or adopts an unknown task.
    public func recoverPublishedArtifacts(names: ProjectCreationNames? = nil) async throws -> ProjectManifest {
        try await recover(markInterrupted: false, names: names ?? creationNames)
    }

    public func assetURL(for asset: ProjectAsset) throws -> URL {
        guard let registered = manifest.assets.first(where: { $0.id == asset.id }), registered == asset else {
            throw ProjectStoreError.missingAsset
        }
        return try registeredAssetURL(for: registered)
    }

    // Call only with the exact current manifest entry. The backup loop already
    // holds that entry and must not rescan the whole library for every file.
    private func registeredAssetURL(for asset: ProjectAsset) throws -> URL {
        try checkLocation()
        if let placements = asset.fileLocations {
            // Consumers receive a verified, task-owned snapshot, never a mutable external URL.
            let data = try readAssetData(asset, limit: WorkflowMediaFormat.descriptor(asset.mediaType)?.maximumBytes ?? 0)
            let folder = try ProjectFiles.openOrCreateDirectory("AssetInputs", in: rootFD)
            defer { Darwin.close(folder) }
            let name = asset.id.uuidString + "-" + placements.sha256 + "." + (WorkflowMediaFormat.descriptor(asset.mediaType)?.suffix ?? "data")
            var info = stat()
            if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard try ProjectFiles.read(relative: name, in: folder, limit: data.count) == data else { throw ProjectStoreError.externalModification }
            } else {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                try ProjectFiles.publish(in: folder, name: name, replacing: false) { fd in try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) } }
            }
            return rootURL.appendingPathComponent("AssetInputs/" + name)
        }
        let file = try openAssetFile(asset)
        Darwin.close(file)
        return rootURL.appendingPathComponent(asset.relativePath)
    }

    /// Re-reads and verifies the registered original before returning display-only audio data.
    /// The service exposes a resource URL plus bounded metadata, never the media bytes themselves.
    public func inspectAudio(documentID: UUID) throws -> ProjectAudioInspection {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let draft = manifest.documents[index].audioDraft,
              draft.id == documentID,
              let asset = manifest.assets.first(where: { $0.id == draft.assetID }),
              asset.role == .original, asset.jobID == nil,
              let metadata = asset.metadata.audio else {
            throw ProjectStoreError.invalidProject("原声文档没有有效的已登记原件。", presentationCode: "project.failure.originalAudioMissingValidOriginal")
        }
        let url = try assetURL(for: asset)
        let inspected = try AudioMediaInspector.inspect(at: url)
        try ProjectFiles.requireRegisteredAudio(inspected, matches: metadata)
        return ProjectAudioInspection(document: draft, asset: asset, url: url,
                                      metadata: metadata, waveform: inspected.waveform)
    }

    public func inspectAudioAsset(id: UUID) throws -> AudioInspection {
        guard let asset = manifest.assets.first(where: { $0.id == id }),
              let metadata = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        let policy = try audioInspectionPolicy(for: asset)
        let inspection = try AudioMediaInspector.inspect(at: try assetURL(for: asset), policy: policy)
        try ProjectFiles.requireRegisteredAudio(inspection, matches: metadata)
        return inspection
    }

    public func exportVideoAsset(id: UUID, to destination: URL) async throws {
        try await exportVideoAsset(id: id, to: destination, checkpoint: nil)
    }

    func exportVideoAsset(id: UUID, to destination: URL,
                          checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) async throws {
        guard let asset = manifest.assets.first(where: { $0.id == id }),
              let registered = asset.metadata.video else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let sourceURL = try await inspectVideoAsset(id: id)
        guard manifest.assets.first(where: { $0.id == id }) == asset else { throw ProjectStoreError.externalModification }
        try checkLocation()
        let source = try openAssetFile(asset)
        defer { Darwin.close(source) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint,
                                       validate: { temporary in
            guard try VideoMediaInspector.contentSHA256(at: temporary, maximumBytes: registered.byteCount)
                    == registered.contentSHA256 else { throw ProjectStoreError.externalModification }
            guard try VideoMediaInspector.contentSHA256(at: sourceURL, maximumBytes: registered.byteCount)
                    == registered.contentSHA256 else { throw ProjectStoreError.externalModification }
        }) { target in
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            var copied: UInt64 = 0
            while true {
                let count = Darwin.read(source, &buffer, buffer.count)
                if count == 0 {
                    guard copied == registered.byteCount else { throw ProjectStoreError.externalModification }
                    break
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ProjectFiles.error()
                }
                guard copied <= registered.byteCount, UInt64(count) <= registered.byteCount - copied else {
                    throw ProjectStoreError.externalModification
                }
                copied += UInt64(count)
                try buffer.withUnsafeBytes { bytes in
                    try ProjectFiles.writeAll(
                        UnsafeRawBufferPointer(rebasing: bytes[..<count]), to: target)
                }
            }
        }
    }

    public func exportAudioAsset(id: UUID, to destination: URL) throws {
        try exportAudioAsset(id: id, to: destination, checkpoint: nil)
    }

    func exportAudioAsset(id: UUID, to destination: URL,
                          checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        guard let asset = manifest.assets.first(where: { $0.id == id }),
              let registered = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let policy = try audioInspectionPolicy(for: asset)
        let sourceURL = try assetURL(for: asset)
        let sourceInspection = try AudioMediaInspector.inspect(at: sourceURL, policy: policy)
        try ProjectFiles.requireRegisteredAudio(sourceInspection, matches: registered)
        let source = try openAssetFile(asset)
        defer { Darwin.close(source) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint,
                                       validate: { temporary in
            let staged = try AudioMediaInspector.inspect(at: temporary, policy: policy)
            try ProjectFiles.requireRegisteredAudio(staged, matches: registered)
        }) { target in
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            while true {
                let count = Darwin.read(source, &buffer, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ProjectFiles.error()
                }
                try buffer.withUnsafeBytes { bytes in
                    try ProjectFiles.writeAll(
                        UnsafeRawBufferPointer(rebasing: bytes[..<count]), to: target)
                }
            }
        }
    }

    /// Copies the selected inode into project ownership before validating the owned bytes.
    /// A failed import may leave only that unregistered file for manual recovery; opening a
    /// project never scans for or guesses ownership of such files.
    public func importAudio(at source: URL, name: String,
                            origin: AudioOrigin = .importedFile) throws -> ProjectManifest {
        try ProjectFiles.validateAudioName(name)
        try checkLocation()
        let imported = try AudioMediaInspector.withOriginalSource(at: source) { sourceFD, byteCount in
            let (assetID, directory) = try ProjectFiles.createAudioDirectory(in: rootFD)
            defer { Darwin.close(directory) }
            let pendingName = "source.pending"
            let destination = openat(directory, pendingName,
                                     O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard destination >= 0 else { throw ProjectFiles.error() }
            do {
                try AudioMediaInspector.copyOriginal(from: sourceFD, byteCount: byteCount, to: destination)
                guard fsync(destination) == 0 else { throw ProjectFiles.error() }
                Darwin.close(destination)
            } catch {
                Darwin.close(destination)
                throw error
            }
            let pendingURL = rootURL.appendingPathComponent("Audio/\(assetID.uuidString)/\(pendingName)")
            let inspection = try AudioMediaInspector.inspect(at: pendingURL)
            let finalName = inspection.format.container == .wav ? "source.wav" : "source.caf"
            guard renameatx_np(directory, pendingName, directory, finalName, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw ProjectStoreError.alreadyExists(finalName) }
                throw ProjectFiles.error()
            }
            guard fsync(directory) == 0 else { throw ProjectFiles.error() }
            return (assetID, inspection, finalName)
        }
        let (assetID, inspection, finalName) = imported
        let directoryName = assetID.uuidString
        let relative = "Audio/\(directoryName)/\(finalName)"
        let audio = AudioAssetMetadata(format: inspection.format, contentSHA256: inspection.contentSHA256,
                                       origin: origin)
        let asset = ProjectAsset(id: assetID, jobID: nil, relativePath: relative,
                                 mediaType: ProjectFiles.audioMediaType(inspection.format.container),
                                 role: .original, metadata: .init(audio: audio), name: name)
        let documentID = UUID()
        let draft = AudioDraftDocument(id: documentID, assetID: assetID)
        let document = ProjectDocument(id: documentID, name: name, kind: .audio, audioDraft: draft)
        var candidate = manifest
        candidate.assets.append(asset)
        candidate.documents.append(document)
        candidate.activeDocumentID = documentID
        try commit(candidate)
        return manifest
    }

    /// Persists the exact capture destination before returning it to a recorder.
    public func reserveAudioCapture(name: String) throws -> AudioCaptureReservation {
        try ProjectFiles.validateAudioName(name)
        try checkLocation()
        let (id, directory) = try ProjectFiles.createAudioDirectory(in: rootFD)
        var retained = false
        defer { if !retained { Darwin.close(directory) } }
        var info = stat()
        guard fstatat(directory, "source.caf", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw ProjectStoreError.alreadyExists("Audio/\(id.uuidString)/source.caf")
        }
        let reservation = AudioCaptureReservation(id: id,
            relativePath: "Audio/\(id.uuidString)/source.caf", name: name)
        var candidate = manifest
        candidate.pendingAudioCaptures.append(reservation)
        try commit(candidate)
        captureDirectories[id] = directory
        retained = true
        return reservation
    }

    public func audioCaptureURL(id: UUID) throws -> URL {
        guard let reservation = manifest.pendingAudioCaptures.first(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待录制的音频预约。", presentationCode: "project.failure.recordingReservationMissing")
        }
        try checkLocation()
        let directory = try retainedCaptureDirectory(id: id)
        try verifyRootedCaptureDirectory(id: id, retained: directory)
        var info = stat()
        let status = fstatat(directory, "source.caf", &info, AT_SYMLINK_NOFOLLOW)
        guard status != 0, errno == ENOENT else {
            throw ProjectStoreError.alreadyExists(reservation.relativePath)
        }
        return rootURL.appendingPathComponent(reservation.relativePath)
    }

    /// Creates the recording leaf exactly once beneath the retained reservation directory.
    /// The returned owner keeps both the leaf and its original parent open through flush.
    func createAudioCaptureFile(id: UUID) throws -> AudioCaptureFile {
        guard let reservation = manifest.pendingAudioCaptures.first(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待录制的音频预约。", presentationCode: "project.failure.recordingReservationMissing")
        }
        try Task.checkCancellation()
        try checkLocation()
        let directory = try retainedCaptureDirectory(id: id)
        try verifyRootedCaptureDirectory(id: id, retained: directory)
        try Task.checkCancellation()
        let descriptor = openat(directory, "source.caf",
                                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists(reservation.relativePath) }
            throw ProjectFiles.error()
        }
        var transferred = false
        var parentDuplicate: Int32 = -1
        defer {
            if !transferred {
                if parentDuplicate >= 0 { Darwin.close(parentDuplicate) }
                Darwin.close(descriptor)
            }
        }
        var rootInfo = stat(), directoryInfo = stat(), fileInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0, fstat(directory, &directoryInfo) == 0,
              fstat(descriptor, &fileInfo) == 0 else { throw ProjectFiles.error() }
        guard fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_nlink == 1 else {
            throw ProjectStoreError.unsafePath(reservation.relativePath)
        }
        parentDuplicate = dup(directory)
        guard parentDuplicate >= 0 else { throw ProjectFiles.error() }
        guard fsync(directory) == 0 else { throw ProjectFiles.error() }
        let capture = AudioCaptureFile(
            id: id, url: rootURL.appendingPathComponent(reservation.relativePath),
            fileDescriptor: descriptor, directoryDescriptor: parentDuplicate,
            rootIdentity: AudioCaptureIdentity(rootInfo),
            directoryIdentity: AudioCaptureIdentity(directoryInfo),
            fileIdentity: AudioCaptureIdentity(fileInfo)
        )
        transferred = true
        return capture
    }

    /// Finalization never removes or rewrites the capture. Any validation or save failure keeps
    /// both the persisted reservation and its raw file available for an explicit retry.
    public func finalizeAudioCapture(id: UUID) throws -> ProjectManifest {
        let capture = try openExistingAudioCapture(id: id)
        return try finalizeAudioCapture(id: id, capture: capture)
    }

    func finalizeAudioCapture(
        id: UUID,
        capture: AudioCaptureFile,
        afterInspection: (@Sendable (Int32) throws -> Void)? = nil
    ) throws -> ProjectManifest {
        guard let reservationIndex = manifest.pendingAudioCaptures.firstIndex(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待恢复的音频预约。", presentationCode: "project.failure.audioRecoveryReservationMissing")
        }
        guard capture.id == id else { throw ProjectStoreError.unsafePath("capture identity") }
        try verifyCapture(capture, expectedFingerprint: nil)
        _ = try capture.sealAndFingerprint()
        if let issue = capture.synchronizeIssue() { throw AudioMediaError.io(issue.reason, presentationCode: issue.code, arguments: issue.arguments ?? [:]) }
        let reservation = manifest.pendingAudioCaptures[reservationIndex]
        let descriptor = try capture.duplicateDescriptor()
        defer { Darwin.close(descriptor) }
        let checked = try AudioMediaInspector.inspectCapture(descriptor: descriptor)
        let inspection = checked.inspection
        guard inspection.format.container == .caf else { throw AudioMediaError.unsupportedFormat }
        try afterInspection?(descriptor)
        try verifyCapture(capture, expectedFingerprint: checked.fingerprint)

        let metadata = AudioAssetMetadata(format: inspection.format,
                                          contentSHA256: inspection.contentSHA256,
                                          origin: .microphone)
        let asset = ProjectAsset(id: id, jobID: nil, relativePath: reservation.relativePath,
                                 mediaType: ProjectFiles.audioMediaType(.caf), role: .original,
                                 metadata: .init(audio: metadata), name: reservation.name)
        let documentID = UUID()
        let document = ProjectDocument(id: documentID, name: reservation.name, kind: .audio,
                                       audioDraft: .init(id: documentID, assetID: id))
        var candidate = manifest
        candidate.pendingAudioCaptures.remove(at: reservationIndex)
        candidate.assets.append(asset)
        candidate.documents.append(document)
        candidate.activeDocumentID = documentID
        // This is the observed-boundary seal: the inode fingerprint used for metadata is
        // checked again immediately before publishing the manifest mutation.
        try verifyCapture(capture, expectedFingerprint: checked.fingerprint)
        try commit(candidate)
        if let directory = captureDirectories.removeValue(forKey: id) { Darwin.close(directory) }
        return manifest
    }

    private func retainedCaptureDirectory(id: UUID) throws -> Int32 {
        if let descriptor = captureDirectories[id] { return descriptor }
        let descriptor = try ProjectFiles.openRelativeDirectory("Audio/\(id.uuidString)", in: rootFD)
        captureDirectories[id] = descriptor
        return descriptor
    }

    private func verifyRootedCaptureDirectory(id: UUID, retained: Int32) throws {
        let rooted = try ProjectFiles.openRelativeDirectory("Audio/\(id.uuidString)", in: rootFD)
        defer { Darwin.close(rooted) }
        var expected = stat(), actual = stat()
        guard fstat(retained, &expected) == 0, fstat(rooted, &actual) == 0 else {
            throw ProjectFiles.error()
        }
        guard AudioCaptureIdentity(expected) == AudioCaptureIdentity(actual) else {
            throw ProjectStoreError.unsafePath("Audio/\(id.uuidString)")
        }
    }

    private func openExistingAudioCapture(id: UUID) throws -> AudioCaptureFile {
        guard let reservation = manifest.pendingAudioCaptures.first(where: { $0.id == id }) else {
            throw ProjectStoreError.invalidProject("找不到待恢复的音频预约。", presentationCode: "project.failure.audioRecoveryReservationMissing")
        }
        try checkLocation()
        let directory = try retainedCaptureDirectory(id: id)
        try verifyRootedCaptureDirectory(id: id, retained: directory)
        let descriptor = openat(directory, "source.caf", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ProjectFiles.error() }
        var transferred = false
        var parentDuplicate: Int32 = -1
        defer {
            if !transferred {
                if parentDuplicate >= 0 { Darwin.close(parentDuplicate) }
                Darwin.close(descriptor)
            }
        }
        var rootInfo = stat(), directoryInfo = stat(), fileInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0, fstat(directory, &directoryInfo) == 0,
              fstat(descriptor, &fileInfo) == 0 else { throw ProjectFiles.error() }
        guard fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_nlink == 1 else {
            throw ProjectStoreError.unsafePath(reservation.relativePath)
        }
        parentDuplicate = dup(directory)
        guard parentDuplicate >= 0 else { throw ProjectFiles.error() }
        let capture = AudioCaptureFile(
            id: id, url: rootURL.appendingPathComponent(reservation.relativePath),
            fileDescriptor: descriptor, directoryDescriptor: parentDuplicate,
            rootIdentity: AudioCaptureIdentity(rootInfo),
            directoryIdentity: AudioCaptureIdentity(directoryInfo),
            fileIdentity: AudioCaptureIdentity(fileInfo)
        )
        transferred = true
        return capture
    }

    private func verifyCapture(_ capture: AudioCaptureFile,
                               expectedFingerprint: AudioCaptureFingerprint?) throws {
        try checkLocation()
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0,
              AudioCaptureIdentity(rootInfo) == capture.rootIdentity else {
            throw ProjectStoreError.unsafePath("project root")
        }
        let retained = try retainedCaptureDirectory(id: capture.id)
        try verifyRootedCaptureDirectory(id: capture.id, retained: retained)
        let held = try capture.currentIdentities()
        guard held.0 == capture.directoryIdentity, held.1 == capture.fileIdentity else {
            throw ProjectStoreError.externalModification
        }
        if let expectedFingerprint,
           try capture.fingerprint() != expectedFingerprint {
            throw ProjectStoreError.externalModification
        }
        var directoryInfo = stat()
        guard fstat(retained, &directoryInfo) == 0,
              AudioCaptureIdentity(directoryInfo) == capture.directoryIdentity else {
            throw ProjectStoreError.unsafePath("Audio/\(capture.id.uuidString)")
        }
        let rootedFile = openat(retained, "source.caf", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard rootedFile >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(rootedFile) }
        var fileInfo = stat()
        guard fstat(rootedFile, &fileInfo) == 0,
              fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_nlink == 1,
              AudioCaptureIdentity(fileInfo) == capture.fileIdentity else {
            throw ProjectStoreError.externalModification
        }
        if let expectedFingerprint,
           AudioCaptureFingerprint(fileInfo) != expectedFingerprint {
            throw ProjectStoreError.externalModification
        }
    }

    public func saveAudioDraft(_ draft: AudioDraftDocument, documentID: UUID,
                               expectedRevision: UInt64) throws -> ProjectManifest {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let current = manifest.documents[index].audioDraft,
              current.id == documentID, draft.id == documentID,
              current.assetID == draft.assetID else {
            throw ProjectStoreError.invalidProject("原声稿与原声文档或原件编号不匹配。", presentationCode: "project.failure.originalAudioDraftIdentityMismatch")
        }
        guard current.revision == expectedRevision else { throw ProjectStoreError.externalModification }
        guard expectedRevision < UInt64.max, draft.revision == expectedRevision + 1 else {
            throw ProjectStoreError.invalidProject("原声稿修订编号必须连续递增且不能溢出。", presentationCode: "project.failure.originalAudioRevisionSequenceInvalid")
        }
        try ProjectFiles.validateAudioDraft(draft, asset: manifest.assets.first { $0.id == draft.assetID })
        var candidate = manifest
        candidate.documents[index].audioDraft = draft
        try commit(candidate)
        return manifest
    }

    public func exportAudioClip(documentID: UUID, range: AudioFrameRange,
                                to destination: URL) throws {
        let index = try documentIndex(documentID)
        guard manifest.documents[index].kind == .audio,
              let draft = manifest.documents[index].audioDraft,
              let asset = manifest.assets.first(where: { $0.id == draft.assetID }),
              let audio = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        try ProjectFiles.validateAudioRange(range, frameCount: audio.format.frameCount)
        try checkLocation()
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else { throw ProjectStoreError.unsafePath(destination.path) }
        let source = try assetURL(for: asset)
        let sourceInspection = try AudioMediaInspector.inspect(at: source)
        try ProjectFiles.requireRegisteredAudio(sourceInspection, matches: audio)
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil, validate: { temporary in
            let output = try AudioMediaInspector.inspect(at: temporary)
            guard output.format.container == .wav, output.format.floatingPoint,
                  output.format.bitDepth == 32, output.format.sampleRate == audio.format.sampleRate,
                  output.format.channelCount == audio.format.channelCount,
                  output.format.frameCount == range.endFrame - range.startFrame else {
                throw AudioMediaError.invalidMedia("选区导出文件的格式或帧数验证失败", presentationCode: "media.audio.invalidMedia.selectionExportValidationFailed")
            }
        }) { target in
            try AudioMediaInspector.writeFloat32WAV(from: source, registered: audio,
                                                    range: range, to: target)
        }
    }

    /// Export is a byte-for-byte copy staged in the system's same-volume replacement
    /// directory. A Save panel grants the destination file, not permission to create siblings.
    /// RENAME_EXCL publishes atomically without replacing a destination that appeared meanwhile.
    public func export(assetID: UUID, to destination: URL) throws {
        try export(assetID: assetID, to: destination, checkpoint: nil)
    }

    func export(assetID: UUID, to destination: URL,
                checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        guard let asset = manifest.assets.first(where: { $0.id == assetID }) else { throw ProjectStoreError.missingAsset }
        try checkLocation()
        guard asset.metadata.video == nil else { throw ProjectStoreError.invalidProject("请使用视频安全导出入口。", presentationCode: "project.failure.safeVideoExportRequired") }
        guard destination.isFileURL, destination.path.hasPrefix("/"),
              !destination.lastPathComponent.isEmpty else { throw ProjectStoreError.unsafePath(destination.path) }
        if let audio = asset.metadata.audio {
            let policy = try audioInspectionPolicy(for: asset)
            let inspection = try AudioMediaInspector.inspect(
                at: try assetURL(for: asset), policy: policy)
            try ProjectFiles.requireRegisteredAudio(inspection, matches: audio)
        }
        let source = try openAssetFile(asset)
        defer { Darwin.close(source) }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint) { target in
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            while true {
                let count = Darwin.read(source, &buffer, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ProjectFiles.error()
                }
                try buffer.withUnsafeBytes { bytes in
                    try ProjectFiles.writeAll(UnsafeRawBufferPointer(rebasing: bytes[..<count]), to: target)
                }
            }
        }
    }

    /// Capture a persisted run, never the current parameter panel. This version identifies
    /// the new export snapshot; schema2 did not record historical asset versions.
    public func prepareRecipePNG(assetID: UUID, disclosure: RecipeDisclosure) throws -> Data {
        if let asset = manifest.assets.first(where: { $0.id == assetID }),
           let job = manifest.jobs.first(where: { $0.id == asset.jobID }), job.imageReferenceAssetID != nil {
            throw ProjectStoreError.invalidProject("此候选需要项目内的参考图，当前 PNG 配方不能完整携带该依赖。请保存项目；仍可普通导出 PNG。", presentationCode: "project.failure.pngRecipeCannotIncludeProjectReference")
        }
        try checkLocation()
        try verifyUnchangedManifest()
        guard let asset = manifest.assets.first(where: { $0.id == assetID }),
              let job = manifest.jobs.first(where: { $0.id == asset.jobID }),
              job.state == .completed, job.artifactIDs.contains(asset.id),
              case .image(let input) = job.request.input else { throw ProjectStoreError.missingAsset }
        let png = try readAssetData(asset, limit: 32 * 1024 * 1024)
        _ = try Self.validateRecipePNG(png)
        func field(_ value: String?) -> RecipeField<String> {
            guard let value, !value.isEmpty, value != "unrecorded" else { return .unknown }
            return .value(value)
        }
        let recipe = GenerationRecipe(assetID: asset.id, assetVersion: UUID(), runID: job.id,
            modelSource: field(job.resultMetadata["modelRepository"]),
            modelRevision: field(job.resultMetadata["modelRevision"] ?? job.request.model.revision),
            weightsManifestSHA256: .unknown, prompt: .value(input.prompt), structuredInputRevision: .notApplicable,
            seed: .value(String(input.seed)), steps: .value(input.steps), guidance: .value(Double(input.guidanceScale)),
            width: .value(input.width), height: .value(input.height), scheduler: .unknown,
            computePrecision: .unknown, quantization: .unknown, implementationVersion: .unknown,
            mediaPayloadSHA256: .unknown, parents: [], claim: .callerDeclared)
        return try PNGRecipeCodec.embedding(recipe, in: png, disclosure: disclosure)
    }

    /// Open only the explicitly selected regular file, with the same no-follow walk as projects.
    public static func readRecipePNG(at url: URL) throws -> (Data, PNGRecipeInspection) {
        guard url.isFileURL else { throw ProjectStoreError.unsafePath(url.path) }
        let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let data = try ProjectFiles.read(relative: url.lastPathComponent, in: parent, limit: 32 * 1024 * 1024)
        return (data, try validateRecipePNG(data))
    }

    public static func readMusicCondition(at url: URL) throws -> (draft: MusicCreationDraft, durationText: String) {
        guard url.isFileURL else { throw ProjectStoreError.unsafePath(url.path) }
        let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let data = try ProjectFiles.read(relative: url.lastPathComponent, in: parent, limit: 128 * 1024)
        return try MusicConditionFile.decode(data)
    }

    public static func publishMusicCondition(_ data: Data, to destination: URL) throws {
        _ = try MusicConditionFile.decode(data)
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil, validate: { temporary in
            let directory = try ProjectFiles.openDirectory(temporary.deletingLastPathComponent())
            defer { Darwin.close(directory) }
            let actual = try ProjectFiles.read(relative: temporary.lastPathComponent, in: directory, limit: 128 * 1024)
            guard actual == data else { throw ProjectStoreError.externalModification }
            _ = try MusicConditionFile.decode(actual)
        }) { target in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: target) }
        }
    }

    public static func publishRecipePNG(_ data: Data, to destination: URL) throws {
        try publishRecipePNG(data, to: destination, checkpoint: nil)
    }

    static func publishRecipePNG(_ data: Data, to destination: URL,
                                 checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?) throws {
        let inspection = try validateRecipePNG(data)
        guard inspection.recipe != nil else { throw PNGRecipeError.invalidRecipe }
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: checkpoint) { target in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: target) }
        }
    }

    /// Source metadata is displayed separately. Only editable prompt/seed enter a NEW draft.
    public func createRecipeDocument(_ recipe: GenerationRecipe, name: String = "From PNG Recipe") throws -> ProjectManifest {
        _ = try GenerationRecipeCodec.encode(recipe, disclosure: .privateArchive)
        guard case .value(let prompt) = recipe.prompt else { throw PNGRecipeError.invalidRecipe }
        let seed: String?
        if case .value(let value) = recipe.seed { seed = value } else { seed = nil }
        return try createDocument(name: name, draft: .init(prompt: prompt, randomSeed: seed == nil, seedText: seed ?? "0"))
    }

    private static func validateRecipePNG(_ data: Data) throws -> PNGRecipeInspection {
        let inspection = try PNGRecipeCodec.inspect(data)
        // Decode bounded pixels without sending compressed profiles, EXIF or arbitrary text
        // to ImageIO. Original chunks remain byte-exact in the actual exported data.
        let bytes = [UInt8](data)
        var pixels = Data(bytes.prefix(8)); var compressed = Data(); var header: [UInt8] = []; var offset = 8
        while offset < bytes.count {
            let length = bytes[offset..<offset+4].reduce(0) { ($0 << 8) | Int($1) }
            let type = String(bytes: bytes[offset+4..<offset+8], encoding: .ascii)!
            let end = offset + 12 + length
            if type == "IHDR" { header = Array(bytes[offset+8..<end-4]) }
            if type == "IDAT" { compressed.append(contentsOf: bytes[offset+8..<end-4]) }
            if ["IHDR", "PLTE", "IDAT", "IEND", "tRNS"].contains(type) { pixels.append(contentsOf: bytes[offset..<end]) }
            offset = end
        }
        try verifyPNGScanlines(compressed, header: header)
        guard let source = CGImageSourceCreateWithData(pixels as CFData, nil),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == inspection.width, image.height == inspection.height else {
            throw ProjectStoreError.invalidImage("PNG")
        }
        return inspection
    }

    /// ImageIO can repair invalid zlib streams. Require exact filtered scanline bytes first,
    /// with a 64KiB output window, declared pixel budget and no compressed metadata parsing.
    private static func verifyPNGScanlines(_ compressed: Data, header: [UInt8]) throws {
        let width = header[0..<4].reduce(0) { $0 << 8 | Int($1) }
        let height = header[4..<8].reduce(0) { $0 << 8 | Int($1) }
        let channels = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4][Int(header[9])]!
        let bits = channels * Int(header[8])
        let passes: [(Int, Int, Int, Int)] = header[12] == 0
            ? [(0, 0, 1, 1)]
            : [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
        var rowStarts = Set<Int>(); var expected = 0
        for (x, y, dx, dy) in passes where width > x && height > y {
            let columns = (width - x + dx - 1) / dx
            let rows = (height - y + dy - 1) / dy
            let rowBytes = (columns * bits + 7) / 8 + 1
            for _ in 0..<rows { rowStarts.insert(expected); expected += rowBytes }
        }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ProjectStoreError.invalidImage("PNG 压缩流")
        }
        defer { inflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: 64 * 1024)
        try compressed.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(raw.count)
            var produced = 0
            while true {
                let previousIn = stream.avail_in
                let status: Int32 = output.withUnsafeMutableBytes { buffer in
                    stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = uInt(buffer.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let count = output.count - Int(stream.avail_out)
                guard produced + count <= expected else { throw ProjectStoreError.invalidImage("PNG 像素数据超长") }
                for offset in 0..<count where rowStarts.contains(produced + offset) {
                    guard output[offset] <= 4 else { throw ProjectStoreError.invalidImage("PNG 滤波数据") }
                }
                produced += count
                if status == Z_STREAM_END {
                    guard stream.avail_in == 0, produced == expected else { throw ProjectStoreError.invalidImage("PNG 压缩流长度") }
                    break
                }
                guard status == Z_OK, count > 0 || stream.avail_in < previousIn else { throw ProjectStoreError.invalidImage("PNG 压缩流损坏") }
            }
        }
    }

    public func flush() throws {
        try checkLocation()
        // Each mutation is already durable. Verify the manifest still exists; a disconnected
        // volume must not be mistaken for a successful close merely because state is in memory.
        try verifyUnchangedManifest()
        guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
    }

    @discardableResult
    private func verifyUnchangedManifest() throws -> Data {
        let data = try ProjectStorageBudget.readManifest(in: rootFD)
        // A rename can succeed before directory sync reports failure. Only our
        // exact attempted bytes may be reconciled; another writer remains an error.
        if let pending = pendingManifest {
            guard data == pending.bytes else { throw ProjectStoreError.externalModification }
            guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
            manifest = pending.value; pendingManifest = nil; validatedWorkflowRead = nil
        }
        let current: ProjectManifest
        do { current = try JSONDecoder().decode(ProjectManifest.self, from: data) }
        catch { throw ProjectStoreError.externalModification }
        guard current == manifest else {
            throw ProjectStoreError.externalModification
        }
        // Swift String equality accepts canonically equivalent Unicode. That is useful for
        // structural JSON equivalence, but a text draft is user-authored bytes: an external
        // normalization change must not be overwritten by this session's next save.
        for (persisted, expected) in zip(current.documents, manifest.documents) {
            switch (persisted.textDraft, expected.textDraft) {
            case let (.some(actual), .some(saved)):
                guard actual.text.utf8.elementsEqual(saved.text.utf8) else {
                    throw ProjectStoreError.externalModification
                }
            case (.none, .none):
                break
            default:
                throw ProjectStoreError.externalModification
            }
            switch (persisted.textSources, expected.textSources) {
            case let (.some(actual), .some(saved)):
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                guard try encoder.encode(actual) == encoder.encode(saved) else {
                    throw ProjectStoreError.externalModification
                }
            case (.none, .none): break
            default: throw ProjectStoreError.externalModification
            }
            switch (persisted.audioDraft, expected.audioDraft) {
            case let (.some(actual), .some(saved)):
                guard actual.note.utf8.elementsEqual(saved.note.utf8),
                      actual.clips.count == saved.clips.count else {
                    throw ProjectStoreError.externalModification
                }
                for (actualClip, savedClip) in zip(actual.clips, saved.clips) {
                    guard actualClip.name.utf8.elementsEqual(savedClip.name.utf8),
                          actualClip.note.utf8.elementsEqual(savedClip.note.utf8) else {
                        throw ProjectStoreError.externalModification
                    }
                }
            case (.none, .none):
                break
            default:
                throw ProjectStoreError.externalModification
            }
            switch (persisted.videoCreation, expected.videoCreation) {
            case let (.some(actual), .some(saved)):
                guard actual.hasSameEditableRepresentation(as: saved) else { throw ProjectStoreError.externalModification }
            case (.none, .none): break
            default: throw ProjectStoreError.externalModification
            }
            switch (persisted.audioCreation, expected.audioCreation) {
            case let (.some(actual), .some(saved)):
                guard actual.prompt.utf8.elementsEqual(saved.prompt.utf8),
                      actual.durationText.utf8.elementsEqual(saved.durationText.utf8),
                      actual.seedText.utf8.elementsEqual(saved.seedText.utf8),
                      actual.stepsText.utf8.elementsEqual(saved.stepsText.utf8),
                      actual.guidanceText.utf8.elementsEqual(saved.guidanceText.utf8),
                      actual.strengthText.utf8.elementsEqual(saved.strengthText.utf8) else {
                    throw ProjectStoreError.externalModification
                }
            case (.none, .none):
                break
            default:
                throw ProjectStoreError.externalModification
            }
        }
        guard current.assets.count == manifest.assets.count else {
            throw ProjectStoreError.externalModification
        }
        for (persisted, expected) in zip(current.assets, manifest.assets) {
            guard persisted.name.utf8.elementsEqual(expected.name.utf8),
                  persisted.note.utf8.elementsEqual(expected.note.utf8),
                  persisted.tags.count == expected.tags.count else {
                throw ProjectStoreError.externalModification
            }
            for (actualTag, savedTag) in zip(persisted.tags, expected.tags) {
                guard actualTag.utf8.elementsEqual(savedTag.utf8) else {
                    throw ProjectStoreError.externalModification
                }
            }
        }
        guard current.pendingAudioCaptures.count == manifest.pendingAudioCaptures.count else {
            throw ProjectStoreError.externalModification
        }
        for (persisted, expected) in zip(current.pendingAudioCaptures, manifest.pendingAudioCaptures) {
            guard persisted.name.utf8.elementsEqual(expected.name.utf8) else {
                throw ProjectStoreError.externalModification
            }
        }
        return data
    }

    /// The host calls this only after all jobs have drained and terminal records are saved.
    /// Failure leaves the session open, so the user can reconnect the drive and retry.
    /// A host with no pending outcome or changed draft may explicitly preserve an external
    /// edit while releasing its session. This never writes the in-memory snapshot over it.
    public func close(preserveExternalChanges: Bool = false) throws {
        guard !isClosed else { return }
        do { try flush() }
        catch ProjectStoreError.externalModification where preserveExternalChanges {
            try checkLocation()
            guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
        }
        for descriptor in captureDirectories.values { Darwin.close(descriptor) }
        captureDirectories.removeAll()
        try ProjectFiles.unlock(lockFD)
        Darwin.close(lockFD)
        Darwin.close(rootFD)
        isClosed = true
        validatedWorkflowRead = nil
    }

    private func recoverOnOpen() async throws -> ProjectStore {
        _ = try await recover(markInterrupted: true, names: creationNames)
        return self
    }

    private func recover(markInterrupted: Bool, names: ProjectCreationNames) async throws -> ProjectManifest {
        try checkLocation()
        let revision = manifest.revision
        var candidate = manifest
        if markInterrupted {
            for index in candidate.documents.indices {
                guard var state = candidate.documents[index].pitchAnalysis, let id = state.selectedAssetID,
                      !state.acceptedAssetIDs.contains(id), !state.expiredAssetIDs.contains(id) else { continue }
                state.expiredAssetIDs.append(id); candidate.documents[index].pitchAnalysis = state
            }
            for index in candidate.jobs.indices where !candidate.jobs[index].state.isTerminal {
                candidate.jobs[index].state = .interrupted
                candidate.jobs[index].error = "上次运行未正常结束。已保留记录，不会自动重新生成。"
                candidate.jobs[index].errorCode = "project.job.interrupted"
                candidate.jobs[index].errorArguments = nil
            }
        }
        let taskFD = try ProjectFiles.openRelativeDirectory("Tasks", in: rootFD)
        defer { Darwin.close(taskFD) }
        let taskNames = try ProjectFiles.directoryNames(taskFD)
        for name in taskNames.sorted() {
            guard let jobID = ProjectFiles.taskOwner(name),
                  let index = candidate.jobs.firstIndex(where: { $0.id == jobID }) else { continue }
            if case .pitch = candidate.jobs[index].request.input { continue }
            if case .singing = candidate.jobs[index].request.input { continue }
            let isAudio: Bool, isVideo: Bool
            switch candidate.jobs[index].request.input {
            case .audio: isAudio = true; isVideo = false
            case .video: isAudio = false; isVideo = true
            default: isAudio = false; isVideo = false
            }
            // One video request publishes at most one candidate. Extra owned task
            // directories remain untouched for diagnosis; they must not invalidate
            // a project that already recovered or registered its candidate.
            if isVideo, !candidate.jobs[index].artifactIDs.isEmpty { continue }
            let relative = isAudio ? "Tasks/\(name)/job/output.wav" :
                (isVideo ? "Tasks/\(name)/output.mp4" : "Tasks/\(name)/image.png")
            guard !candidate.assets.contains(where: { $0.relativePath == relative }) else { continue }
            do {
                // Inspect the final entry through a safely opened directory descriptor as well;
                // AT_SYMLINK_NOFOLLOW alone does not protect intermediate path components.
                let publishedDirectory = try ProjectFiles.openRelativeDirectory(name, in: taskFD)
                var leafDirectory = publishedDirectory
                if isAudio {
                    guard name == name.lowercased() else {
                        Darwin.close(publishedDirectory)
                        throw ProjectStoreError.unsafePath(relative)
                    }
                    do {
                        leafDirectory = try ProjectFiles.openRelativeDirectory("job", in: publishedDirectory)
                    } catch {
                        Darwin.close(publishedDirectory)
                        throw error
                    }
                    Darwin.close(publishedDirectory)
                }
                var info = stat()
                let leaf = isAudio ? "output.wav" : (isVideo ? "output.mp4" : "image.png")
                let status = fstatat(leafDirectory, leaf, &info, AT_SYMLINK_NOFOLLOW)
                let failure = errno
                Darwin.close(leafDirectory)
                // Partial directories are normal after interruption. A missing final leaf is not an error.
                if status != 0, failure == ENOENT { continue }
                guard status == 0 else { throw ProjectStoreError.io(String(cString: strerror(failure)), presentationCode: "project.failure.systemError", arguments: ["systemCode": String(failure)]) }
                let asset: ProjectAsset
                if case .video(let video) = candidate.jobs[index].request.input {
                    let url = rootURL.appendingPathComponent(relative)
                    _ = try ProjectFiles.relativeVideoArtifact(url, root: rootURL, jobID: jobID)
                    let metadata = try await VideoMediaInspector.inspect(at: url, expected: video)
                    try checkLocation()
                    guard manifest.revision == revision else { throw ProjectStoreError.externalModification }
                    asset = ProjectAsset(jobID: jobID, relativePath: relative, mediaType: "video/mp4",
                        metadata: .init(width: metadata.width, height: metadata.height, video: metadata),
                        name: names.recoveredVideo)
                } else if case .audio(let audio) = candidate.jobs[index].request.input {
                    let url = rootURL.appendingPathComponent(relative)
                    let inspection = try AudioMediaInspector.inspect(at: url, policy: .generated)
                    guard inspection.format.container == .wav,
                          inspection.format.sampleRate == Double(audio.outputSampleRate),
                          inspection.format.channelCount == 2,
                          inspection.format.floatingPoint, inspection.format.bitDepth == 32,
                          inspection.format.frameCount == (try ProjectFiles.expectedAudioFrames(audio)) else {
                        throw AudioMediaError.invalidMedia("恢复的生成音频与固定请求不一致", presentationCode: "media.audio.invalidMedia.recoveredAudioMismatch")
                    }
                    let audioMetadata = AudioAssetMetadata(format: inspection.format,
                                                           contentSHA256: inspection.contentSHA256,
                                                           origin: .modelGenerated)
                    asset = ProjectAsset(jobID: jobID, relativePath: relative,
                                         mediaType: "audio/wav", role: .result,
                                         metadata: .init(audio: audioMetadata),
                                         name: names.candidateName(candidate.assets.count + 1))
                } else {
                    let metadata = try readPNG(relative: relative, job: candidate.jobs[index])
                    asset = ProjectAsset(jobID: jobID, relativePath: relative, metadata: metadata,
                                         name: names.candidateName(candidate.assets.count + 1))
                }
                candidate.assets.append(asset)
                candidate.jobs[index].artifactIDs.append(asset.id)
                if candidate.jobs[index].state != .completed {
                    if (!isAudio && !isVideo) || !candidate.jobs[index].state.isTerminal {
                        candidate.jobs[index].state = .interrupted
                    }
                    candidate.jobs[index].errorCode = isVideo ? "project.job.recoveredVideo" : isAudio ? "project.job.recoveredAudio" : "project.job.recoveredImage"
                    candidate.jobs[index].errorArguments = nil
                    candidate.jobs[index].error = isVideo ? "已恢复未登记的视频；权威完成记录缺失，不能采用为成功候选。" : isAudio
                        ? "已恢复生成后尚未登记的音频；权威完成记录缺失，不能采用为成功候选。"
                        : "已恢复生成后尚未登记的图片；任务完整结束记录缺失，请检查作品。"
                }
            } catch {
                // Keep both the original file and job record for diagnosis. Never turn corrupt
                // or redirected files into artwork just to make project opening succeed.
                candidate.jobs[index].errorCode = isVideo ? "project.job.recoveryFailedVideo" : isAudio ? "project.job.recoveryFailedAudio" : "project.job.recoveryFailedImage"
                candidate.jobs[index].errorArguments = WorkflowIssue.causeArguments(for: error)
                candidate.jobs[index].error = isVideo ? "发现未登记视频，但无法安全恢复：\(error.localizedDescription)" : isAudio
                    ? "发现未登记的音频，但无法安全恢复：\(error.localizedDescription)"
                    : "发现未登记的图片，但无法安全恢复：\(error.localizedDescription)"
            }
        }
        try checkLocation()
        guard manifest.revision == revision else { throw ProjectStoreError.externalModification }
        if candidate != manifest { try commit(candidate) }
        return manifest
    }

    private func readPNG(relative: String, job: ProjectJob) throws -> MediaMetadata {
        let data = try ProjectFiles.read(relative: relative, in: rootFD, limit: 64 * 1_024 * 1_024)
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        guard data.starts(with: signature),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0, width <= 32_768, height <= 32_768,
              width * height <= 100_000_000 else { throw ProjectStoreError.invalidImage(relative) }
        if case .image(let request) = job.request.input {
            guard width == request.width, height == request.height else { throw ProjectStoreError.invalidImage(relative) }
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == width, image.height == height else { throw ProjectStoreError.invalidImage(relative) }
        return MediaMetadata(width: width, height: height,
                             bitDepth: properties[kCGImagePropertyDepth as String] as? Int,
                             colorSpace: properties[kCGImagePropertyProfileName as String] as? String)
    }

    private func checkLocation() throws {
        guard !isClosed else { throw ProjectStoreError.io("项目会话已关闭，请重新打开项目", presentationCode: "project.failure.projectSessionClosed") }
        let current = try ProjectFiles.openDirectory(rootURL)
        defer { Darwin.close(current) }
        guard try sameDirectory(current) else {
            throw ProjectStoreError.io("项目位置已改变，请重新定位项目", presentationCode: "project.failure.projectLocationChanged")
        }
    }

    private func sameDirectory(_ descriptor: Int32) throws -> Bool {
        var expected = stat(), actual = stat()
        guard fstat(rootFD, &expected) == 0, fstat(descriptor, &actual) == 0 else { throw ProjectFiles.error() }
        return expected.st_dev == actual.st_dev && expected.st_ino == actual.st_ino
    }

    #if DEBUG
    func checkManifestAfterRename(_ value: ProjectManifest, failure: @Sendable () throws -> Void) throws {
        try withoutActuallyEscaping(failure) { try commit(value, afterRename: $0) }
    }
    func checkManifestInterruption(_ value: ProjectManifest, beforeWrite: @Sendable () throws -> Void) throws {
        try withoutActuallyEscaping(beforeWrite) { try commit(value, beforeWrite: $0) }
    }
    #endif
    private func commit(_ value: ProjectManifest, beforeWrite: (() throws -> Void)? = nil,
                        beforeRename: () throws -> Void = {}, afterRename: (() throws -> Void)? = nil) throws {
        try checkLocation()
        // flock protects cooperating sessions; also detect an editor that ignores the lock.
        // This is an optimistic check, not a promise of exclusion against hostile concurrent writes.
        let baseIdentity = try ProjectFiles.regularFingerprint(Self.manifestFilename, in: rootFD)
        let base = try verifyUnchangedManifest()
        guard value.revision == manifest.revision else {
            throw ProjectStoreError.io("上次保存已恢复，当前修改基于旧版本；请重试此操作。", presentationCode: "project.failure.saveRecoveredRetryOperation")
        }
        guard manifest.revision < UInt64.max else {
            throw ProjectStoreError.invalidProject("项目修订编号已经达到上限，无法安全保存更多更改。", presentationCode: "project.failure.projectRevisionLimitPreventsSave")
        }
        var candidate = value
        candidate.revision = manifest.revision + 1
        candidate.updatedAt = Date()
        try ProjectFiles.validate(candidate)
        let bytes = try ProjectFiles.manifestData(candidate)
        var published = false
        do {
            try ProjectFiles.publish(in: rootFD, name: Self.manifestFilename, replacing: true, beforeRename: {
                try ProjectFiles.requireManifestBase(base, identity: baseIdentity, in: rootFD) {
                    try beforeRename()
                    try checkLocation()
                }
            }, afterRename: {
                published = true
                try afterRename?()
            }) { descriptor in
                try beforeWrite?()
                try bytes.withUnsafeBytes { try ProjectFiles.writeAll($0, to: descriptor) }
                if isTemporaryChatStorage { ChatTemporaryStorage.markTemporaryFile(descriptor, in: rootFD, bytes: bytes) }
            }
        } catch {
            if published { pendingManifest = (bytes, candidate) }
            throw error
        }
        manifest = candidate; pendingManifest = nil
    }
}

enum ProjectFiles {
    static func error() -> ProjectStoreError {
        let code = errno
        return .io(String(cString: strerror(code)), presentationCode: "project.failure.systemError", arguments: ["systemCode": String(code)])
    }

    static func projectURL(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), url.pathExtension.lowercased() == ProjectPackageFormat.filenameExtension,
              url.standardizedFileURL.path == url.path else { throw ProjectStoreError.unsafePath(url.path) }
        _ = try components(String(url.path.dropFirst()))
        return url.standardizedFileURL
    }

    static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") }) else {
            throw ProjectStoreError.unsafePath(path)
        }
        return parts
    }

    /// Walk every component using directory descriptors; a renamed/symlinked ancestor cannot
    /// redirect a write outside the project between a path check and the actual operation.
    static func openDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw ProjectStoreError.unsafePath(url.path) }
        // A security-scoped grant covers the selected project, not directory listings of
        // every ancestor. O_SEARCH permits anchored traversal without requesting
        // those unrelated listings, while O_NOFOLLOW still rejects every symlink.
        let descriptor = Darwin.open("/", O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw error() }
        if url.path == "/" { return descriptor }
        do {
            let result = try descend(try components(String(url.path.dropFirst())), from: descriptor, leafFlags: O_SEARCH)
            Darwin.close(descriptor)
            return result
        } catch { Darwin.close(descriptor); throw error }
    }

    static func descend(_ parts: [String], from parent: Int32, leafFlags: Int32 = O_RDONLY) throws -> Int32 {
        var current = dup(parent)
        guard current >= 0 else { throw error() }
        for (index, part) in parts.enumerated() {
            let access = index == parts.count - 1 ? leafFlags : O_SEARCH
            let next = openat(current, part, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = errno
            Darwin.close(current)
            guard next >= 0 else {
                if failure == ELOOP || failure == ENOTDIR { throw ProjectStoreError.unsafePath(part) }
                throw ProjectStoreError.io("\(part)：\(String(cString: strerror(failure)))", presentationCode: "project.failure.projectPathOperationFailed", arguments: ["part": String(describing: part)].merging(WorkflowIssue.causeArguments(for: NSError(domain: NSPOSIXErrorDomain, code: Int(failure)), name: "cause")) { _, value in value })
            }
            current = next
        }
        return current
    }

    static func openRelativeDirectory(_ relative: String, in root: Int32) throws -> Int32 {
        try descend(components(relative), from: root)
    }

    static func openOrCreateDirectory(_ name: String, in root: Int32) throws -> Int32 {
        guard try components(name).count == 1 else { throw ProjectStoreError.unsafePath(name) }
        if mkdirat(root, name, 0o700) == 0 {
            guard fsync(root) == 0 else { throw error() }
        } else if errno != EEXIST {
            throw error()
        }
        return try openRelativeDirectory(name, in: root)
    }

    static func openRelativeFile(_ relative: String, in root: Int32) throws -> Int32 {
        var parts = try components(relative)
        let filename = parts.removeLast()
        let parent = try descend(parts, from: root)
        defer { Darwin.close(parent) }
        let descriptor = openat(parent, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw error() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw ProjectStoreError.unsafePath(relative)
        }
        return descriptor
    }

    static func read(relative: String, in root: Int32, limit: Int, cancellable: Bool = false) throws -> Data {
        let descriptor = try openRelativeFile(relative, in: root)
        defer { Darwin.close(descriptor) }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            if cancellable { try Task.checkCancellation() }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { return result }
            if count < 0 {
                if errno == EINTR { continue }
                throw error()
            }
            guard result.count <= limit - count else { throw ProjectStoreError.invalidProject("文件超过当前工作台的安全读取上限。", presentationCode: "project.failure.fileExceedsSafeReadLimit") }
            result.append(contentsOf: buffer[..<count])
        }
    }

    static func unlock(_ descriptor: Int32) throws {
        while flock(descriptor, LOCK_UN) != 0 {
            if errno != EINTR { throw error() }
        }
    }

    static func lock(in root: Int32) throws -> Int32 {
        let descriptor = openat(root, ".project.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw error() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw ProjectStoreError.unsafePath(".project.lock")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw ProjectStoreError.io("此项目已被另一窗口或应用实例打开", presentationCode: "project.failure.projectAlreadyOpen")
        }
        return descriptor
    }

    static func manifestData(_ manifest: ProjectManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let limit = ProjectStorageBudget.manifestLimit(version: manifest.schemaVersion, assets: manifest.assets.count)
        // Avoid encoding a large asset library twice. Keep the compact fallback
        // even for small legacy projects with a large editable document.
        if manifest.assets.count < 8_192 {
            let pretty = try encoder.encode(manifest)
            if pretty.count <= limit { return pretty }
        }
        encoder.outputFormatting.remove(.prettyPrinted)
        let data = try encoder.encode(manifest)
        guard data.count <= limit,
              ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalProjectBytes) else {
            throw ProjectStoreError.invalidProject("项目清单超过当前工作台的 32 MiB 上限，请新建项目；本次更改尚未写入。", presentationCode: "project.failure.projectManifestExceedsSizeLimit")
        }
        return data
    }

    static func writeManifest(_ manifest: ProjectManifest, in root: Int32, replacing: Bool) throws {
        let data = try manifestData(manifest)
        try publish(in: root, name: ProjectStore.manifestFilename, replacing: replacing) { descriptor in
            try data.withUnsafeBytes { try writeAll($0, to: descriptor) }
        }
    }

    private static func optionalRegularFingerprint(_ name: String, in root: Int32) throws -> AssetFileFingerprint? {
        var info = stat()
        guard fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw error()
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw ProjectStoreError.unsafePath(name) }
        return AssetFileFingerprint(info)
    }

    /// Only inspect the directory entry. A link is never a source for a backup.
    struct ChatEntry: Equatable {
        let identity: AssetFileFingerprint
        let regular: Bool
        let links: nlink_t
    }

    static func chatEntry(in root: Int32) throws -> ChatEntry? {
        var info = stat()
        guard fstatat(root, "quick-chat.json", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw error()
        }
        let regular = info.st_mode & S_IFMT == S_IFREG
        guard regular || info.st_mode & S_IFMT == S_IFLNK else {
            throw ProjectStoreError.unsafePath("quick-chat.json")
        }
        return ChatEntry(identity: AssetFileFingerprint(info),
                         regular: regular && info.st_nlink == 1, links: info.st_nlink)
    }

    // publish checks ownership of the hidden name. Also reject an in-place edit
    // on the same inode while we re-read the originals and backups.
    private static func publishMigrationFile(_ bytes: Data, as name: String, in root: Int32,
                                             replacing: Bool, beforeRename: () throws -> Void) throws {
        var staged: Int32 = -1
        try publish(in: root, name: name, replacing: replacing, beforeRename: {
            var info = stat()
            guard fstat(staged, &info) == 0, info.st_size == bytes.count else {
                throw ProjectStoreError.externalModification
            }
            let identity = AssetFileFingerprint(info)
            try beforeRename()
            guard fstat(staged, &info) == 0, AssetFileFingerprint(info) == identity else {
                throw ProjectStoreError.externalModification
            }
        }) { descriptor in
            staged = descriptor
            try bytes.withUnsafeBytes { try writeAll($0, to: descriptor) }
        }
    }

    /// Only identical original bytes authorize reusing an interrupted migration's backup.
    private static func preserve(_ original: Data, as name: String, in root: Int32,
                                 verifySources: () throws -> Void) throws -> AssetFileFingerprint {
        if let existing = try optionalRegularFingerprint(name, in: root) {
            guard existing.byteCount == original.count,
                  try read(relative: name, in: root, limit: original.count) == original else {
                throw ProjectStoreError.invalidProject("已有的格式升级备份与当前项目不同，已保留两者；请检查后再升级。", presentationCode: "project.failure.existingUpgradeBackupMismatch")
            }
            // The previous opener may have died between rename and directory sync.
            guard fsync(root) == 0 else { throw error() }
            return existing
        }
        try publishMigrationFile(original, as: name, in: root, replacing: false, beforeRename: verifySources)
        return try regularFingerprint(name, in: root)
    }

    // Do not allocate a buffer the size of an untrusted legacy index. Only
    // publish a new backup if its source and staged file are still the same.
    private static func preserveChat(_ source: AssetFileFingerprint, as name: String, in root: Int32,
                                     verify: () throws -> Void) throws -> AssetFileFingerprint {
        func stream(_ path: String, expected: AssetFileFingerprint, into target: Int32? = nil) throws -> SHA256.Digest {
            let fd = try openRelativeFile(path, in: root)
            defer { Darwin.close(fd) }
            var digest = SHA256(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var remaining = expected.byteCount
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Darwin.read(fd, &buffer, min(buffer.count, Int(remaining)))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ProjectStoreError.externalModification }
                try buffer.withUnsafeBytes { bytes in
                    let block = UnsafeRawBufferPointer(rebasing: bytes[..<count])
                    digest.update(bufferPointer: block)
                    if let target { try writeAll(block, to: target) }
                }
                remaining -= Int64(count)
            }
            guard try regularFingerprint(path, in: root) == expected else {
                throw ProjectStoreError.externalModification
            }
            return digest.finalize()
        }
        var checksum: SHA256.Digest?
        if try optionalRegularFingerprint(name, in: root) == nil {
            var staged: Int32 = -1
            try publish(in: root, name: name, replacing: false, beforeRename: {
                var info = stat()
                guard fstat(staged, &info) == 0, info.st_size == source.byteCount else {
                    throw ProjectStoreError.externalModification
                }
                let before = AssetFileFingerprint(info)
                try verify()
                guard fstat(staged, &info) == 0, AssetFileFingerprint(info) == before else {
                    throw ProjectStoreError.externalModification
                }
            }) { fd in
                staged = fd
                checksum = try stream("quick-chat.json", expected: source, into: fd)
            }
        }
        let stamp = try regularFingerprint(name, in: root)
        let original = try checksum ?? stream("quick-chat.json", expected: source)
        guard stamp.byteCount == source.byteCount, try stream(name, expected: stamp) == original else {
            throw ProjectStoreError.invalidProject("Mismatched upgrade backup.", presentationCode: "project.failure.existingUpgradeBackupMismatch")
        }
        guard fsync(root) == 0 else { throw error() }
        return stamp
    }

    /// The only commit marker is project.json. Until it changes the old reader
    /// still owns both live files and a retry can check both immutable originals.
    fileprivate static func migrate(_ legacy: ProjectManifest, original: Data, identity: AssetFileFingerprint,
                                    in root: Int32, checkpoint: (@Sendable (ProjectMigrationCheckpoint) throws -> Void)?,
                                    verifyLocation: () throws -> Void) throws -> ProjectManifest {
        try validate(legacy, allowingLegacySchema: true)
        var migrated = legacy
        migrated.schemaVersion = ProjectManifest.currentSchemaVersion
        // Only formats predating text-sources lack notebooks. Schema10 already owns
        // authoritative snapshots and immutable prompt history, which must survive.
        if legacy.schemaVersion <= 9 {
            for index in migrated.documents.indices where migrated.documents[index].kind == .text {
                migrated.documents[index].textSources = TextSourcesNotebook()
            }
        }
        guard migrated.revision < UInt64.max else {
            throw ProjectStoreError.invalidProject("项目修订编号已经达到上限，无法安全升级。", presentationCode: "project.failure.projectRevisionLimitPreventsUpgrade")
        }
        migrated.revision += 1
        migrated.updatedAt = Date()
        try validate(migrated)
        let backup = "project.v\(legacy.schemaVersion).backup.json"
        let chatBackup = "quick-chat.v\(legacy.schemaVersion).backup.json"
        // Preserve bytes, even if the old schema cannot be decoded. The chat
        // reader owns validation independently of the manifest migration.
        let chatIdentity = try chatEntry(in: root)
        if chatIdentity?.regular == false {
            Logger(subsystem: "project.storage", category: "migration")
                .notice("Skipped linked chat index during migration")
        }
        func verifySources() throws {
            try verifyLocation()
            guard try regularFingerprint(ProjectStore.manifestFilename, in: root) == identity,
                  try chatEntry(in: root) == chatIdentity else {
                throw ProjectStoreError.externalModification
            }
        }
        try verifySources()
        let saved = try preserve(original, as: backup, in: root, verifySources: verifySources)
        try checkpoint?(.backupDurable)
        try verifySources()
        let savedChat: AssetFileFingerprint?
        if let entry = chatIdentity, entry.regular {
            savedChat = try preserveChat(entry.identity, as: chatBackup, in: root) {
                try checkpoint?(.chatBackupStaged)
                try verifySources()
            }
        } else { savedChat = nil }
        try checkpoint?(.beforePublication)
        let data = try manifestData(migrated)
        try publishMigrationFile(data, as: ProjectStore.manifestFilename, in: root, replacing: true) {
            try checkpoint?(.manifestStaged)
            try verifySources()
            guard try regularFingerprint(backup, in: root) == saved,
                  try read(relative: backup, in: root, limit: original.count) == original,
                  try optionalRegularFingerprint(chatBackup, in: root) == savedChat else {
                throw ProjectStoreError.externalModification
            }
            try requireManifestBase(original, identity: identity, in: root) {
                try verifySources()
                guard try regularFingerprint(backup, in: root) == saved,
                      try optionalRegularFingerprint(chatBackup, in: root) == savedChat else {
                    throw ProjectStoreError.externalModification
                }
            }
        }
        try checkpoint?(.publicationDurable)
        return migrated
    }

    static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw error() }
            offset += count
        }
    }

    static func regularFingerprint(_ name: String, in parent: Int32) throws -> AssetFileFingerprint {
        guard let identity = try optionalRegularFingerprint(name, in: parent) else { throw error() }
        return identity
    }

    fileprivate static func requireManifestBase(_ bytes: Data, identity: AssetFileFingerprint, in root: Int32,
                                                verifyDependencies: () throws -> Void = {}) throws {
        let name = ProjectStore.manifestFilename
        guard try regularFingerprint(name, in: root) == identity,
              try read(relative: name, in: root, limit: bytes.count) == bytes else {
            throw ProjectStoreError.externalModification
        }
        try verifyDependencies()
        guard try regularFingerprint(name, in: root) == identity else { throw ProjectStoreError.externalModification }
    }

    fileprivate static func matchesDirectory(_ descriptor: Int32, named name: String, in parent: Int32) -> Bool {
        var held = stat(), named = stat()
        return fstat(descriptor, &held) == 0 && fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
            named.st_mode & S_IFMT == S_IFDIR && held.st_dev == named.st_dev && held.st_ino == named.st_ino
    }

    static func publish(in parent: Int32, name: String, replacing: Bool,
                        beforeRename: () throws -> Void = {},
                        afterRename: (() throws -> Void)? = nil, write: (Int32) throws -> Void) throws {
        let temporary = ".d-\(UUID().uuidString).partial"
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw error() }
        func ownsTemporary() -> Bool {
            var held = stat(), named = stat()
            return fstat(descriptor, &held) == 0 && held.st_nlink == 1 &&
                fstatat(parent, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
                named.st_dev == held.st_dev && named.st_ino == held.st_ino && named.st_nlink == 1
        }
        var renamed = false
        defer {
            if !renamed && ownsTemporary() { _ = unlinkat(parent, temporary, 0) }
            Darwin.close(descriptor)
        }
        try write(descriptor)
        guard fsync(descriptor) == 0 else { throw error() }
        try beforeRename()
        guard ownsTemporary() else { throw ProjectStoreError.externalModification }
        if replacing {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw ProjectStoreError.unsafePath(name) }
            guard renameat(parent, temporary, parent, name) == 0 else { throw error() }
        } else {
            guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw ProjectStoreError.alreadyExists(name) }
                throw error()
            }
        }
        renamed = true
        try afterRename?()
        guard fsync(parent) == 0 else { throw error() }
    }

    static func publishExport(to destination: URL, parent: Int32,
                              checkpoint: (@Sendable (ProjectExportCheckpoint) throws -> Void)?,
                              validate: ((URL) throws -> Void)? = nil,
                              write: (Int32) throws -> Void) throws {
        _ = try components(destination.lastPathComponent)
        // Apple documents this API for atomic safe-save on the destination's volume:
        // https://developer.apple.com/documentation/foundation/filemanager/url(for:in:appropriatefor:create:)
        let temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: destination, create: true)
        // Only the OS-created temporary directory is canonicalized. User-selected destination
        // components still go through the unchanged O_NOFOLLOW descriptor walk above.
        guard let resolved = realpath(temporary.path, nil) else { throw error() }
        defer { free(resolved) }
        let location = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let directory = try openDirectory(location)
        defer { Darwin.close(directory) }
        var temporaryInfo = stat(), destinationInfo = stat()
        guard fstat(directory, &temporaryInfo) == 0, fstat(parent, &destinationInfo) == 0 else { throw error() }
        defer {
            // Remove only this operation's empty directory, never recursively delete content
            // whose ownership is unknown. The temporary filename is handled by its own defer.
            if let owner = try? openDirectory(location.deletingLastPathComponent()) {
                var current = stat()
                if fstatat(owner, location.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   current.st_dev == temporaryInfo.st_dev, current.st_ino == temporaryInfo.st_ino {
                    _ = unlinkat(owner, location.lastPathComponent, AT_REMOVEDIR)
                }
                Darwin.close(owner)
            }
        }
        guard temporaryInfo.st_dev == destinationInfo.st_dev else {
            throw ProjectStoreError.io("系统未能提供与导出目标同卷的临时位置，无法安全完成原子导出", presentationCode: "project.failure.sameVolumeExportTemporaryLocationUnavailable")
        }
        let name = "export-\(UUID().uuidString).partial"
        let descriptor = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw error() }
        defer { Darwin.close(descriptor); _ = unlinkat(directory, name, 0) }
        try write(descriptor)
        guard fsync(descriptor) == 0 else { throw error() }
        let temporaryFile = location.appendingPathComponent(name)
        try validate?(temporaryFile)
        try checkpoint?(.contentDurable(temporaryFile))
        try validate?(temporaryFile)
        guard renameatx_np(directory, name, parent, destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists(destination.path) }
            throw error()
        }
        try checkpoint?(.published(destination))
        // After publication no failure path deletes the delivered file. In particular, a
        // disconnected volume during directory synchronization must not trigger a rollback.
        guard fsync(parent) == 0 else {
            throw ProjectStoreError.io("导出文件已发布并保留，但无法确认目标目录已同步：\(String(cString: strerror(errno)))", presentationCode: "project.failure.exportPublishedDirectorySyncUnconfirmed", arguments: WorkflowIssue.causeArguments(for: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)), name: "cause"))
        }
    }

    static func taskOwner(_ name: String) -> UUID? {
        guard name.count == 73 else { return nil }
        let separator = name.index(name.startIndex, offsetBy: 36)
        guard name[separator] == "-", UUID(uuidString: String(name[name.index(after: separator)...])) != nil else { return nil }
        return UUID(uuidString: String(name[..<separator]))
    }

    static func relativeArtifact(_ url: URL, root: URL, jobID: UUID) throws -> String {
        let prefix = root.path + "/"
        guard url.isFileURL, url.path.hasPrefix(prefix), url.standardizedFileURL.path == url.path else {
            throw ProjectStoreError.unsafePath(url.path)
        }
        let relative = String(url.path.dropFirst(prefix.count))
        let parts = try components(relative)
        guard parts.count == 3, parts[0] == "Tasks", taskOwner(parts[1]) == jobID, parts[2] == "image.png" else {
            throw ProjectStoreError.unsafePath(relative)
        }
        return relative
    }

    static func relativeVideoArtifact(_ url: URL, root: URL, jobID: UUID) throws -> String {
        let prefix = root.path + "/"
        guard url.isFileURL, url.path.hasPrefix(prefix), url.standardizedFileURL.path == url.path else {
            throw ProjectStoreError.unsafePath(url.path)
        }
        let relative = String(url.path.dropFirst(prefix.count)), parts = try components(relative)
        guard parts.count == 3, parts[0] == "Tasks", parts[1] == parts[1].lowercased(),
              taskOwner(parts[1]) == jobID, parts[2] == "output.mp4" else { throw ProjectStoreError.unsafePath(relative) }
        return relative
    }

    static func relativeAudioArtifact(_ url: URL, root: URL, jobID: UUID) throws -> String {
        let prefix = root.path + "/"
        guard url.isFileURL, url.path.hasPrefix(prefix),
              url.standardizedFileURL.path == url.path else {
            throw ProjectStoreError.unsafePath(url.path)
        }
        let relative = String(url.path.dropFirst(prefix.count))
        let parts = try components(relative)
        guard parts.count == 4, parts[0] == "Tasks",
              parts[1] == parts[1].lowercased(), taskOwner(parts[1]) == jobID,
              parts[2] == "job", parts[3] == "output.wav" else {
            throw ProjectStoreError.unsafePath(relative)
        }
        return relative
    }

    static func directoryNames(_ descriptor: Int32) throws -> [String] {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw error() }
        guard let directory = fdopendir(duplicate) else { Darwin.close(duplicate); throw error() }
        defer { closedir(directory) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw error() }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { result.append(name) }
        }
        return result
    }

    static func createAudioDirectory(in root: Int32) throws -> (UUID, Int32) {
        var info = stat()
        if fstatat(root, "Audio", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw error() }
            if mkdirat(root, "Audio", 0o700) != 0, errno != EEXIST { throw error() }
            guard fsync(root) == 0 else { throw error() }
        }
        let audio = try openRelativeDirectory("Audio", in: root)
        defer { Darwin.close(audio) }
        for _ in 0..<128 {
            let id = UUID()
            guard mkdirat(audio, id.uuidString, 0o700) == 0 else {
                if errno == EEXIST { continue }
                throw error()
            }
            guard fsync(audio) == 0 else { throw error() }
            let directory = try openRelativeDirectory(id.uuidString, in: audio)
            return (id, directory)
        }
        throw ProjectStoreError.io("无法分配唯一的音频目录", presentationCode: "project.failure.uniqueAudioDirectoryUnavailable")
    }

    static func audioMediaType(_ container: AudioContainer) -> String {
        container == .wav ? "audio/wav" : "audio/x-caf"
    }

    static func requireRegisteredAudio(_ inspection: AudioInspection,
                                       matches metadata: AudioAssetMetadata) throws {
        guard inspection.format == metadata.format,
              inspection.contentSHA256 == metadata.contentSHA256 else {
            throw ProjectStoreError.externalModification
        }
    }

    static func inspectionPolicy(for asset: ProjectAsset,
                                 jobs: [ProjectJob]) throws -> AudioInspectionPolicy {
        guard let audio = asset.metadata.audio else { throw ProjectStoreError.missingAsset }
        if asset.relativePath.hasPrefix("WorkflowAssets/") {
            guard asset.jobID == nil, let format = WorkflowMediaFormat.descriptor(asset.mediaType), format.kind == .audio,
                  asset.relativePath == "WorkflowAssets/\(asset.id.uuidString)/content.\(format.suffix)" else { throw ProjectStoreError.missingAsset }
            return asset.role == .original ? .workflowOriginal : .generated
        }
        switch audio.origin {
        case .programGenerated: throw ProjectStoreError.invalidProject("程序音频必须属于有来源记录的流程资产。", presentationCode: "project.failure.programAudioRequiresWorkflowProvenance")
        case .importedFile, .microphone:
            guard asset.role == .original, asset.jobID == nil else {
                throw ProjectStoreError.invalidProject("原声音频登记关系无效。", presentationCode: "project.failure.originalAudioRegistrationInvalid")
            }
            return .original
        case .modelGenerated:
            guard asset.role == .result, let jobID = asset.jobID,
                  let job = jobs.first(where: { $0.id == jobID }),
                  job.artifactIDs.contains(asset.id) else {
                throw ProjectStoreError.invalidProject("生成音频缺少可信任务关系。", presentationCode: "project.failure.generatedAudioJobMissing")
            }
            guard case .audio = job.request.input else {
                throw ProjectStoreError.invalidProject("生成音频对应的任务类型无效。", presentationCode: "project.failure.generatedAudioJobTypeInvalid")
            }
            return .generated
        }
    }

    static func validateCreationSource(_ format: AudioFormatInfo) throws {
        guard format.container == .wav, format.sampleRate == 44_100,
              format.channelCount == 2 else { throw AudioMediaError.unsupportedFormat }
    }

    static func validateCurrentAudioProfile(_ request: AudioRequest) throws {
        try request.validate()
        if request.noteSequence != nil || request.ace != nil { return }
        guard let diffusion = request.diffusion, request.seed <= UInt64(UInt32.max) - 1,
              (1...100).contains(diffusion.steps), diffusion.guidanceScale.isFinite,
              (1...15).contains(diffusion.guidanceScale) else {
            throw ProjectStoreError.invalidProject("音频请求超出当前支持的 seed、steps 或 guidance 范围。", presentationCode: "project.failure.audioRequestParametersOutOfRange")
        }
    }

    static func expectedAudioFrames(_ request: AudioRequest) throws -> Int64 {
        if let source = request.source { return source.frameCount }
        if let sequence = request.noteSequence { return Int64(sequence.durationFrames) * 1_920 }
        let value = request.durationSeconds * 44_100
        let rounded = value.rounded(.toNearestOrEven)
        guard value.isFinite, value > 0, rounded.isFinite,
              rounded > 0, rounded < Double(Int64.max) else {
            throw ProjectStoreError.invalidProject("音频请求帧数不可表示。", presentationCode: "project.failure.audioFrameCountUnrepresentable")
        }
        return Int64(rounded)
    }

    /// ACE reports requested and delivered clocks separately; never crop to fake equality.
    static func expectedWorkflowAudioFrames(_ request: AudioRequest, details: [String: String]) throws -> Int64 {
        guard request.ace != nil else { return try expectedAudioFrames(request) }
        let frameValue = (request.durationSeconds * 48_000).rounded()
        guard request.durationSeconds <= 600,
              let requested = Int64(exactly: frameValue), requested > 0,
              requested <= Int64.max - 96_000,
              details["profile"] == ACERequest.fixedProfile,
              details["requestedFrames"].flatMap(Int64.init) == requested,
              details["effectiveFrames"].flatMap(Int64.init) == requested,
              let delivered = details["deliveredFrames"].flatMap(Int64.init),
              delivered > 0, delivered <= max(requested, 245_760) + 96_000,
              details["tailPaddingFrames"].flatMap(Int64.init) == max(0, delivered - requested),
              details["shortfallFrames"].flatMap(Int64.init) == max(0, requested - delivered) else {
            throw ProjectStoreError.invalidProject("ACE产物缺少与实际请求一致的时长记录。", presentationCode: "project.failure.aceDurationEvidenceMissing")
        }
        return delivered
    }

    static func validateAudioName(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= AudioLimits.maximumNameBytes else {
            throw ProjectStoreError.invalidProject("原声名称不能为空且不能超过 256 个 UTF-8 字节。", presentationCode: "project.failure.audioNameInvalid")
        }
    }

    static func validateAudioRange(_ range: AudioFrameRange, frameCount: Int64) throws {
        guard range.startFrame >= 0, range.startFrame < range.endFrame,
              range.endFrame <= frameCount else { throw AudioMediaError.invalidRange }
    }

    static func validateAudioFormat(_ format: AudioFormatInfo,
                                    policy: AudioInspectionPolicy = .original) throws {
        guard format.sampleRate.isFinite, (8_000...96_000).contains(format.sampleRate),
              format.channelCount == 1 || format.channelCount == 2,
              (format.floatingPoint && format.bitDepth == 32) ||
                (!format.floatingPoint && [16, 24, 32].contains(format.bitDepth)),
              format.frameCount > 0 else {
            throw ProjectStoreError.invalidProject("原声音频格式元数据无效。", presentationCode: "project.failure.audioFormatMetadataInvalid")
        }
        let duration = Double(format.frameCount) / format.sampleRate
        guard duration.isFinite, duration <= policy.maximumSeconds else {
            throw ProjectStoreError.invalidProject("原声音频时长元数据超出限制。", presentationCode: "project.failure.audioDurationMetadataOutOfRange")
        }
    }

    static func validateAudioDraft(_ draft: AudioDraftDocument, asset: ProjectAsset?) throws {
        guard let asset, let audio = asset.metadata.audio, asset.role == .original, asset.jobID == nil else {
            throw ProjectStoreError.invalidProject("原声稿引用的原件不存在或类型不正确。", presentationCode: "project.failure.audioOriginalMissing")
        }
        guard draft.note.utf8.count <= AudioLimits.maximumNoteBytes,
              draft.clips.count <= AudioLimits.maximumClips,
              Set(draft.clips.map(\.id)).count == draft.clips.count,
              draft.selectedClipID == nil || draft.clips.contains(where: { $0.id == draft.selectedClipID }) else {
            throw ProjectStoreError.invalidProject("原声稿的备注、片段数量、编号或选择无效。", presentationCode: "project.failure.audioDraftFieldsInvalid")
        }
        for clip in draft.clips {
            try validateAudioName(clip.name)
            guard clip.note.utf8.count <= AudioLimits.maximumNoteBytes else {
                throw ProjectStoreError.invalidProject("原声片段备注超过 16 KiB UTF-8 上限。", presentationCode: "project.failure.audioClipNoteTooLarge")
            }
            try validateAudioRange(clip.range, frameCount: audio.format.frameCount)
        }
    }

    static func validate(_ value: ProjectManifest, allowingLegacySchema: Bool = false) throws {
        guard value.schemaVersion == ProjectManifest.currentSchemaVersion ||
              (allowingLegacySchema && ProjectManifest.readableSchemaVersions.contains(value.schemaVersion)) else {
            throw ProjectStoreError.unsupportedSchema(value.schemaVersion)
        }
        guard !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.documents.isEmpty,
              Set(value.documents.map(\.id)).count == value.documents.count,
              value.documents.contains(where: { $0.id == value.activeDocumentID }),
              Set(value.jobs.map(\.id)).count == value.jobs.count,
              Set(value.assets.map(\.id)).count == value.assets.count,
              Set(value.assets.map(\.relativePath)).count == value.assets.count,
              Set(value.pendingAudioCaptures.map(\.id)).count == value.pendingAudioCaptures.count,
              Set(value.pendingAudioCaptures.map(\.relativePath)).count == value.pendingAudioCaptures.count else {
            throw ProjectStoreError.invalidProject("项目名称为空，文档选择无效，或包含重复的文档、任务、作品编号。", presentationCode: "project.failure.manifestIdentitiesInvalid")
        }
        guard value.documents.allSatisfy({ $0.kind == .text || $0.textSources == nil }) else {
            throw ProjectStoreError.invalidProject("非文字文档包含文字资料记录。", presentationCode: "project.failure.nonTextDocumentHasSources")
        }
        let documents = Set(value.documents.map(\.id))
        let jobs = Dictionary(uniqueKeysWithValues: value.jobs.map { ($0.id, $0) })
        let assets = Dictionary(uniqueKeysWithValues: value.assets.map { ($0.id, $0) })
        let assetPaths = Set(value.assets.map(\.relativePath))
        for reservation in value.pendingAudioCaptures {
            try validateAudioName(reservation.name)
            guard reservation.relativePath == "Audio/\(reservation.id.uuidString)/source.caf",
                  assets[reservation.id] == nil, !assetPaths.contains(reservation.relativePath) else {
                throw ProjectStoreError.invalidProject("待录音预约路径、编号或作品登记冲突。", presentationCode: "project.failure.captureReservationConflict")
            }
        }
        for job in value.jobs {
            if job.imageReferenceAssetID != nil {
                guard case .image = job.request.input else {
                    throw ProjectStoreError.invalidProject("非图像任务不能包含参考图来源。", presentationCode: "project.failure.nonImageJobHasReferences")
                }
            }
            guard documents.contains(job.documentID), job.id == job.request.id,
                  Set(job.artifactIDs).count == job.artifactIDs.count,
                  job.artifactIDs.allSatisfy({ assets[$0]?.jobID == job.id }),
                  job.state != .completed || !job.artifactIDs.isEmpty else {
                throw ProjectStoreError.invalidProject("任务与作品的对应关系已损坏。", presentationCode: "project.failure.jobArtworkRelationshipInvalid")
            }
            try job.request.validate()
            guard let document = value.documents.first(where: { $0.id == job.documentID }) else {
                throw ProjectStoreError.invalidProject("任务缺少文档。", presentationCode: "project.failure.jobDocumentMissing")
            }
            switch job.request.input {
            case .singing:
                throw ProjectStoreError.invalidTransition
            case .pitch(let request):
                guard value.schemaVersion >= 12, let draft = document.audioDraft, document.kind == .audio,
                      request.source.documentID == document.id, request.source.assetID == draft.assetID,
                      request.source.documentRevision <= draft.revision, job.artifactIDs.count <= 1,
                      let original = assets[draft.assetID], let media = original.metadata.audio,
                      request.source.contentSHA256 == media.contentSHA256,
                      request.source.sampleRate == media.format.sampleRate,
                      request.source.frameCount == media.format.frameCount, media.format.channelCount == 1,
                      job.request.model.revision == PitchAnalysisRequest.modelSHA256,
                      request.inputURL.path.hasSuffix("/PitchInputs/\(job.id.uuidString)/input.f32") else {
                    throw ProjectStoreError.invalidProject("音高分析任务不属于原声文档。", presentationCode: "project.failure.pitchJobDocumentMismatch")
                }
            case .video(let request):
                guard value.schemaVersion >= 8, document.kind == .video, document.videoCreation != nil,
                      job.artifactIDs.count <= 1 else { throw ProjectStoreError.invalidProject("视频任务归属无效。", presentationCode: "project.failure.videoJobOwnerInvalid") }
                try VideoExecutionCapability.wan21.validate(request)
            case .image(let image):
                guard document.kind == .image else {
                    throw ProjectStoreError.invalidProject("图像任务不属于图像文档。", presentationCode: "project.failure.imageJobDocumentMismatch")
                }
                if let reference = image.referenceImage {
                    guard value.supportsImageReferences, let id = job.imageReferenceAssetID,
                          let asset = assets[id], asset.mediaType == "image/png",
                          asset.metadata.imageContentSHA256 != nil,
                          reference.url.path.hasSuffix("/ImageInputs/\(job.id.uuidString)/reference.rgb") else {
                        throw ProjectStoreError.invalidProject("参考图片任务的来源或输入路径无效。", presentationCode: "project.failure.referenceImageJobSourceInvalid")
                    }
                    try ImageExecutionCapability.scalableKlein4B.validate(image)
                } else if job.imageReferenceAssetID != nil || image.executionProfile == ImageExecutionCapability.referenceKlein4B.profile {
                    throw ProjectStoreError.invalidProject("参考图片任务不能省略输入。", presentationCode: "project.failure.referenceImageJobInputMissing")
                }
            case .audio(let request):
                guard document.kind == .audio, document.audioCreation != nil else {
                    throw ProjectStoreError.invalidProject("音频任务不属于声音创作文档。", presentationCode: "project.failure.audioJobDocumentMismatch")
                }
                try validateCurrentAudioProfile(request)
                if let sourceID = document.sourceAssetID {
                    guard let sourceAsset = assets[sourceID], let metadata = sourceAsset.metadata.audio,
                          metadata.format.sampleRate.isFinite else {
                        throw ProjectStoreError.invalidProject("音频任务的来源元数据无效。", presentationCode: "project.failure.audioJobSourceMetadataInvalid")
                    }
                    try validateAudioFormat(metadata.format,
                        policy: metadata.origin == .modelGenerated ? .generated : .original)
                    guard metadata.format.sampleRate.rounded() == metadata.format.sampleRate,
                          let source = request.source,
                          source.url.path.hasSuffix("/AudioInputs/\(job.id.uuidString)/source.wav"),
                          source.sha256 == metadata.contentSHA256,
                          source.frameCount == metadata.format.frameCount,
                          source.sampleRate == Int(metadata.format.sampleRate),
                          source.channels == metadata.format.channelCount,
                          request.operation != .generate else {
                        throw ProjectStoreError.invalidProject("音频任务的来源快照关系无效。", presentationCode: "project.failure.audioJobSourceSnapshotInvalid")
                    }
                } else {
                    guard request.source == nil, request.operation == .generate else {
                        throw ProjectStoreError.invalidProject("无来源声音创作包含参考音频任务。", presentationCode: "project.failure.sourcelessAudioHasReferenceJob")
                    }
                }
            case .text:
                throw ProjectStoreError.invalidProject("项目媒体任务不能登记文字请求。", presentationCode: "project.failure.mediaJobCannotRegisterText")
            }
        }
        for asset in value.assets {
            guard !asset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProjectStoreError.invalidProject("作品名称不能为空。", presentationCode: "project.failure.artworkNameEmpty")
            }
            let validatedTags: [String]
            do { validatedTags = try LibraryTags.validate(asset.tags) }
            catch { throw ProjectStoreError.invalidProject("作品标签无效。", presentationCode: "project.failure.artworkTagsInvalid") }
            guard asset.tags.count == validatedTags.count,
                  zip(asset.tags, validatedTags).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) else {
                throw ProjectStoreError.invalidProject("作品标签未采用有效的持久化形式。", presentationCode: "project.failure.artworkTagStorageInvalid")
            }
            if let placements = asset.fileLocations {
                guard value.schemaVersion >= 20 else { throw ProjectStoreError.invalidProject("素材位置需要v20项目。", presentationCode: "project.failure.assetLocationSchemaRequired") }
                try placements.validate()
            }
            _ = try components(asset.relativePath)
            if let jobID = asset.jobID {
                guard let job = jobs[jobID], job.artifactIDs.contains(asset.id) else {
                    throw ProjectStoreError.invalidProject("作品缺少对应的任务记录。", presentationCode: "project.failure.artworkJobMissing")
                }
            }
            let isDeclaredAudio = asset.metadata.audio != nil || asset.mediaType == "audio/wav" ||
                asset.mediaType == "audio/x-caf" || asset.relativePath.hasPrefix("Audio/")
            if asset.relativePath.hasPrefix("WorkflowAssets/") {
                guard value.schemaVersion >= 16, value.workflowSnapshot != nil,
                      asset.jobID == nil, asset.role == .original || asset.role == .result,
                      let format = WorkflowMediaFormat.descriptor(asset.mediaType),
                      asset.relativePath == "WorkflowAssets/\(asset.id.uuidString)/content.\(format.suffix)",
                      value.schemaVersion >= (format.kind == .text || format.kind == .image ? 16 : 17) else {
                    throw ProjectStoreError.invalidProject("流程资产的路径或类型无效。", presentationCode: "project.failure.workflowAssetPathOrTypeInvalid")
                }
                if format.kind == .audio {
                    guard let audio = asset.metadata.audio, asset.metadata.video == nil, asset.metadata.pitch == nil,
                          asset.metadata.width == nil, asset.metadata.height == nil,
                          asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil,
                          audioMediaType(audio.format.container) == asset.mediaType,
                          PitchSourceIdentity.isDigest(audio.contentSHA256),
                          (asset.role == .original ? audio.origin == .importedFile : [.modelGenerated, .programGenerated].contains(audio.origin)) else {
                        throw ProjectStoreError.invalidProject("流程音频的来源或格式不一致。", presentationCode: "project.failure.workflowAudioSourceOrFormatMismatch")
                    }
                    // Workflow request/receipt validation below applies the model-specific bound.
                    try validateAudioFormat(audio.format, policy: asset.role == .original ? .workflowOriginal : .aceGenerated)
                } else if format.kind == .video {
                    guard let video = asset.metadata.video, video.width == asset.metadata.width,
                          video.height == asset.metadata.height, video.width > 0, video.height > 0,
                          video.frameCount > 0, video.frameRate.numerator > 0, video.frameRate.denominator > 0,
                          video.codec == "h264", (!video.hasAudio || value.schemaVersion >= 19), video.byteCount > 0,
                          video.byteCount <= format.maximumBytes, PitchSourceIdentity.isDigest(video.contentSHA256),
                          asset.metadata.audio == nil, asset.metadata.pitch == nil else {
                        throw ProjectStoreError.invalidProject("流程视频的格式不一致。", presentationCode: "project.failure.workflowVideoFormatMismatch")
                    }
                    try video.validateStoredMedia()
                } else {
                    guard asset.metadata.audio == nil, asset.metadata.video == nil, asset.metadata.pitch == nil else {
                        throw ProjectStoreError.invalidProject("流程媒体不得携带另一类型的元数据。", presentationCode: "project.failure.workflowMediaMetadataTypeMismatch")
                    }
                }
            } else if asset.mediaType == PitchAnalysisResult.mediaType || asset.metadata.pitch != nil {
                guard value.schemaVersion >= 12, asset.mediaType == PitchAnalysisResult.mediaType,
                      asset.role == .result, let metadata = asset.metadata.pitch, let jobID = asset.jobID,
                      let job = jobs[jobID], case .pitch(let request) = job.request.input,
                      asset.relativePath == "Tasks/\(jobID.uuidString)/pitch.json", metadata.source == request.source,
                      PitchSourceIdentity.isDigest(metadata.contentSHA256),
                      metadata.interpretationVersion == "equal-tempered-contiguous-5-v1",
                      asset.metadata.audio == nil, asset.metadata.video == nil, asset.metadata.width == nil,
                      asset.metadata.height == nil, asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil,
                      asset.metadata.imageContentSHA256 == nil else { throw ProjectStoreError.invalidProject("音高分析资产格式无效。", presentationCode: "project.failure.pitchAssetFormatInvalid") }
            } else if asset.metadata.video != nil || asset.mediaType.hasPrefix("video/") {
                guard value.schemaVersion >= 8, let metadata = asset.metadata.video,
                      asset.metadata.audio == nil, asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil,
                      asset.metadata.width == metadata.width, asset.metadata.height == metadata.height,
                      asset.mediaType == "video/mp4", asset.role == .result,
                      let jobID = asset.jobID, let job = jobs[jobID], case .video(let request) = job.request.input else {
                    throw ProjectStoreError.invalidProject("视频作品格式或任务关系无效。", presentationCode: "project.failure.videoArtworkJobInvalid")
                }
                _ = try relativeVideoArtifact(URL(fileURLWithPath: "/project/" + asset.relativePath),
                                              root: URL(fileURLWithPath: "/project"), jobID: jobID)
                try metadata.validate(matching: request)
            } else if isDeclaredAudio {
                guard let audio = asset.metadata.audio,
                      asset.metadata.width == nil, asset.metadata.height == nil,
                      asset.metadata.bitDepth == nil, asset.metadata.colorSpace == nil else {
                    throw ProjectStoreError.invalidProject("音频作品不能伪装为图片或缺少音频元数据。", presentationCode: "project.failure.audioArtworkMetadataMissing")
                }
                try validateAudioName(asset.name)
                guard asset.note.utf8.count <= AudioLimits.maximumNoteBytes else {
                    throw ProjectStoreError.invalidProject("原声作品备注超过 16 KiB UTF-8 上限。", presentationCode: "project.failure.audioArtworkNoteTooLarge")
                }
                guard audio.contentSHA256.count == 64,
                      audio.contentSHA256.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
                    throw ProjectStoreError.invalidProject("音频作品 SHA-256 元数据无效。", presentationCode: "project.failure.audioArtworkDigestInvalid")
                }
                switch audio.origin {
                case .programGenerated: throw ProjectStoreError.invalidProject("程序音频不得伪装为旧任务或录音。", presentationCode: "project.failure.programAudioOriginMismatch")
                case .importedFile, .microphone:
                    let expectedExtension = audio.format.container == .wav ? "wav" : "caf"
                    guard asset.jobID == nil, asset.role == .original,
                          asset.relativePath == "Audio/\(asset.id.uuidString)/source.\(expectedExtension)",
                          asset.mediaType == audioMediaType(audio.format.container) else {
                        throw ProjectStoreError.invalidProject("原声音频路径、角色或媒体类型无效。", presentationCode: "project.failure.originalAudioLocationInvalid")
                    }
                    try validateAudioFormat(audio.format)
                case .modelGenerated:
                    let parts = try components(asset.relativePath)
                    guard asset.role == .result, let jobID = asset.jobID,
                          let job = jobs[jobID], case .audio(let request) = job.request.input,
                          asset.mediaType == "audio/wav",
                          parts.count == 4, parts[0] == "Tasks",
                          parts[1] == parts[1].lowercased(), taskOwner(parts[1]) == jobID,
                          parts[2] == "job", parts[3] == "output.wav",
                          audio.format.container == .wav, audio.format.sampleRate == Double(request.outputSampleRate),
                          audio.format.channelCount == 2, audio.format.floatingPoint,
                          audio.format.bitDepth == 32,
                          audio.format.frameCount == (try expectedAudioFrames(request)) else {
                        throw ProjectStoreError.invalidProject("生成音频路径、角色或格式无效。", presentationCode: "project.failure.generatedAudioLocationInvalid")
                    }
                    try validateAudioFormat(audio.format, policy: .generated)
                }
            } else if asset.metadata.audio != nil {
                throw ProjectStoreError.invalidProject("非音频作品不能包含音频元数据。", presentationCode: "project.failure.nonAudioHasAudioMetadata")
            } else if asset.role == .original && asset.metadata.imageContentSHA256 != nil {
                // Explicitly selecting a legacy original pins its digest without relocating it.
                // Safe relative paths are validated above; only new import publication owns the UUID layout.
                guard value.supportsImageReferences, asset.jobID == nil, asset.mediaType == "image/png" else {
                    throw ProjectStoreError.invalidProject("原参考图的路径或身份无效。", presentationCode: "project.failure.referenceImageIdentityInvalid")
                }
            } else if asset.role == .result {
                let parts = try components(asset.relativePath)
                guard asset.jobID != nil, parts.count == 3, parts[0] == "Tasks",
                      taskOwner(parts[1]) == asset.jobID, parts[2] == "image.png",
                      asset.mediaType == "image/png",
                      asset.jobID.flatMap({ jobs[$0] }).map({ if case .image = $0.request.input { true } else { false } }) == true else {
                    throw ProjectStoreError.unsafePath(asset.relativePath)
                }
            }
            for dimension in [asset.metadata.width, asset.metadata.height, asset.metadata.bitDepth].compactMap({ $0 }) {
                guard dimension > 0 else { throw ProjectStoreError.invalidProject("媒体元数据包含无效尺寸或位深。", presentationCode: "project.failure.mediaDimensionsOrDepthInvalid") }
            }
            if let digest = asset.metadata.imageContentSHA256 {
                guard value.supportsImageReferences, asset.mediaType == "image/png", digest.utf8.count == 64,
                      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw ProjectStoreError.invalidProject("参考图摘要无效。", presentationCode: "project.failure.referenceImageDigestInvalid")
                }
            }
        }
        for document in value.documents {
            if let pitch = document.pitchAnalysis {
                guard value.schemaVersion >= 12, document.audioDraft != nil,
                      pitch.acceptedAssetIDs.count <= value.assets.count, pitch.rejectedAssetIDs.count <= value.assets.count,
                      pitch.expiredAssetIDs.count <= value.assets.count,
                      Set(pitch.expiredAssetIDs).count == pitch.expiredAssetIDs.count,
                      Set(pitch.expiredAssetIDs).isDisjoint(with: pitch.acceptedAssetIDs),
                      Set(pitch.acceptedAssetIDs).count == pitch.acceptedAssetIDs.count,
                      Set(pitch.rejectedAssetIDs).count == pitch.rejectedAssetIDs.count,
                      Set(pitch.acceptedAssetIDs).isDisjoint(with: pitch.rejectedAssetIDs) else {
                    throw ProjectStoreError.invalidProject("音高候选决定记录无效。", presentationCode: "project.failure.pitchDecisionInvalid")
                }
                for id in pitch.acceptedAssetIDs + pitch.rejectedAssetIDs + pitch.expiredAssetIDs + [pitch.selectedAssetID].compactMap({ $0 }) {
                    guard let asset = assets[id], asset.metadata.pitch != nil, let jobID = asset.jobID,
                          jobs[jobID]?.documentID == document.id, jobs[jobID]?.state == .completed else {
                        throw ProjectStoreError.invalidProject("音高候选不属于当前原声。", presentationCode: "project.failure.pitchCandidateOwnerMismatch")
                    }
                }
                if let selected = pitch.selectedAssetID, pitch.rejectedAssetIDs.contains(selected) {
                    throw ProjectStoreError.invalidProject("拒绝的音高候选不能选中。", presentationCode: "project.failure.rejectedPitchCandidateSelected")
                }
            }

            if let reference = document.draft.referenceImageAssetID {
                guard value.supportsImageReferences, document.kind == .image,
                      let asset = assets[reference], asset.mediaType == "image/png",
                      asset.metadata.imageContentSHA256 != nil else {
                    throw ProjectStoreError.invalidProject("图像草稿的参考来源无效。", presentationCode: "project.failure.imageDraftReferenceInvalid")
                }
            }
            guard !document.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProjectStoreError.invalidProject("探索文档名称不能为空。", presentationCode: "project.failure.documentNameEmpty")
            }
            guard document.kind == .video || document.videoCreation == nil else {
                throw ProjectStoreError.invalidProject("非视频文档不能包含视频创作稿。", presentationCode: "project.failure.nonVideoHasVideoDraft")
            }
            switch document.kind {
            case .video:
                guard value.schemaVersion >= 8, let creation = document.videoCreation,
                      document.audioDraft == nil, document.audioCreation == nil, document.textDraft == nil,
                      document.sourceAssetID == nil,
                      Set(creation.rejectedAssetIDs).count == creation.rejectedAssetIDs.count else {
                    throw ProjectStoreError.invalidProject("视频文档内容或候选关系无效。", presentationCode: "project.failure.videoDocumentContentsInvalid")
                }
                for id in creation.rejectedAssetIDs {
                    guard let asset = assets[id], asset.metadata.video != nil,
                          let jobID = asset.jobID, jobs[jobID]?.documentID == document.id else {
                        throw ProjectStoreError.invalidProject("拒绝的视频候选不属于本创作稿。", presentationCode: "project.failure.rejectedVideoCandidateOwnerMismatch")
                    }
                }
            case .image:
                guard document.textDraft == nil, document.audioDraft == nil,
                      document.audioCreation == nil,
                      document.sourceAssetID.flatMap({ assets[$0]?.metadata.audio }) == nil,
                      document.sourceAssetID.flatMap({ assets[$0]?.metadata.video }) == nil else {
                    throw ProjectStoreError.invalidProject("图像文档不能包含文字稿。", presentationCode: "project.failure.imageDocumentHasTextDraft")
                }
            case .text:
                guard let textDraft = document.textDraft, textDraft.id == document.id,
                      document.audioDraft == nil, document.audioCreation == nil,
                      document.sourceAssetID == nil, document.adoptedAssetID == nil,
                      document.selectedAssetID == nil else {
                    throw ProjectStoreError.invalidProject("文字文档包含无效内容或图像引用。", presentationCode: "project.failure.textDocumentContentsInvalid")
                }
                try TextDraftDocument.validate(textDraft.text)
                if value.schemaVersion >= 10 {
                    guard let sources = document.textSources else {
                        throw ProjectStoreError.invalidProject("文字资料记录缺失。", presentationCode: "project.failure.textSourcesRecordMissing")
                    }
                    try TextSourcesArchive.validate(sources)
                    guard sources.records.allSatisfy({ $0.submission.targetDocumentID == document.id }) else {
                        throw ProjectStoreError.invalidProject("回答属于其他文字文档。", presentationCode: "project.failure.answerDocumentMismatch")
                    }
                } else if document.textSources != nil {
                    throw ProjectStoreError.invalidProject("旧项目包含未经声明的文字资料记录。", presentationCode: "project.failure.legacySourcesUndeclared")
                }
            case .audio:
                guard document.textDraft == nil,
                      (document.audioDraft == nil) != (document.audioCreation == nil) else {
                    throw ProjectStoreError.invalidProject("音频文档必须且只能包含原声稿或声音创作稿。", presentationCode: "project.failure.audioDocumentDraftInvalid")
                }
                if let draft = document.audioDraft {
                    guard draft.id == document.id, document.sourceAssetID == nil,
                          document.adoptedAssetID == nil, document.selectedAssetID == nil else {
                        throw ProjectStoreError.invalidProject("原声文档包含创作引用或编号不匹配。", presentationCode: "project.failure.originalAudioDraftOwnerMismatch")
                    }
                    try validateAudioDraft(draft, asset: assets[draft.assetID])
                } else if let creation = document.audioCreation {
                    guard Set(creation.rejectedAssetIDs).count == creation.rejectedAssetIDs.count else {
                        throw ProjectStoreError.invalidProject("声音创作包含重复的拒绝候选。", presentationCode: "project.failure.audioCreationDuplicateRejections")
                    }
                    if let sourceID = document.sourceAssetID {
                        guard let source = assets[sourceID], source.metadata.audio != nil,
                              source.role == .original || (source.role == .result &&
                                source.jobID.flatMap({ jobs[$0]?.state }) == .completed),
                              creation.operation != .generate else {
                            throw ProjectStoreError.invalidProject("声音创作来源或操作无效。", presentationCode: "project.failure.audioCreationSourceOrOperationInvalid")
                        }
                    } else if creation.operation != .generate {
                        throw ProjectStoreError.invalidProject("参考音频操作缺少固定来源。", presentationCode: "project.failure.referenceAudioSourceMissing")
                    }
                }
            }
            if let source = document.sourceAssetID, assets[source] == nil {
                throw ProjectStoreError.invalidProject("探索文档引用的来源作品不存在。", presentationCode: "project.failure.documentSourceArtworkMissing")
            }
            func isCandidate(_ id: UUID) -> Bool {
                guard let asset = assets[id], asset.role == .result, let jobID = asset.jobID else { return false }
                guard jobs[jobID]?.documentID == document.id else { return false }
                if let creation = document.videoCreation {
                    return jobs[jobID]?.state == .completed && !creation.rejectedAssetIDs.contains(id)
                }
                if let creation = document.audioCreation {
                    return jobs[jobID]?.state == .completed && !creation.rejectedAssetIDs.contains(id)
                }
                return true
            }
            if let creation = document.audioCreation,
               creation.rejectedAssetIDs.contains(where: { id in
                   guard let asset = assets[id], asset.role == .result, let jobID = asset.jobID else { return true }
                   return jobs[jobID]?.documentID != document.id
               }) {
                throw ProjectStoreError.invalidProject("拒绝候选不属于声音创作文档。", presentationCode: "project.failure.rejectedAudioCandidateOwnerMismatch")
            }
            if let adopted = document.adoptedAssetID, !isCandidate(adopted) {
                throw ProjectStoreError.invalidProject("采用的作品不属于该探索文档。", presentationCode: "project.failure.adoptedArtworkOwnerMismatch")
            }
            if let selected = document.selectedAssetID,
               !(isCandidate(selected) || selected == document.sourceAssetID || selected == document.draft.referenceImageAssetID) {
                throw ProjectStoreError.invalidProject("选中的作品不属于该探索文档或其来源。", presentationCode: "project.failure.selectedArtworkOwnerMismatch")
            }
        }
    }
}

// Workflow records extend the existing project owner. There is no second database or project lock.
extension ProjectStore {
    private static func workflowHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func workflowState() throws -> WorkflowStoredState {
        try checkLocation(); try verifyUnchangedManifest()
        return try readWorkflowState(for: manifest)
    }

    private func readWorkflowState(for manifest: ProjectManifest) throws -> WorkflowStoredState {
        guard let pointer = manifest.workflowSnapshot else { return .init(archive: WorkflowArchive(revision: emptyWorkflowRevision)) }
        guard pointer.byteCount > 0, pointer.byteCount <= ProjectStorageBudget.workflowBytes,
              PitchSourceIdentity.isDigest(pointer.sha256) else { throw WorkflowIssue("流程快照索引无效。", code: "project.failure.workflowSnapshotIndexInvalid") }
        let diskBytes = try ProjectFiles.read(relative: pointer.relativePath, in: rootFD, limit: pointer.byteCount)
        guard diskBytes.count == pointer.byteCount, Self.workflowHash(diskBytes) == pointer.sha256 else {
            throw WorkflowIssue("流程快照与已保存摘要不符；已停止写入，不覆盖原记录。", code: "project.failure.workflowSnapshotDigestMismatch")
        }
        if let cached = validatedWorkflowRead, cached.pointer == pointer,
           cached.diskBytes == diskBytes, cached.assets == manifest.assets {
            try cached.history?.verify(in: rootFD)
            return .init(archive: cached.archive)
        }
        // A changed or read-only snapshot must not retain a previous validation result.
        validatedWorkflowRead = nil
        let (data, history) = try WorkflowHistory.read(diskBytes, in: rootFD)
        try ProjectStorageBudget.checkWorkflow(data)
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { throw WorkflowIssue("流程快照已损坏，原件已保留。", code: "project.failure.workflowSnapshotCorrupt") }
        guard WorkflowArchive.supportedVersions.contains(header.version) else {
            return .init(archive: nil, readOnlyReason: "流程格式 v\(header.version) 尚不支持；原始数据与连接已保留，只读。", originalBytes: data, readOnlyCode: "workflow.readOnly.version", readOnlyArguments: ["version": String(header.version)])
        }
        if let identity = try WorkflowArchiveInspection.unknownOperation(in: data) {
            return .init(archive: nil, readOnlyReason: "未知操作或版本：\(identity)。保留整份原始流程，只读。", originalBytes: data, readOnlyCode: "workflow.readOnly.operation", readOnlyArguments: ["identity": identity])
        }
        var archive: WorkflowArchive
        do { archive = try decoder.decode(WorkflowArchive.self, from: data) }
        catch { throw WorkflowIssue("流程数据无法解码；原始数据已保留。", code: "project.failure.workflowDataDecodeFailed") }
        // Unknown properties must never disappear through Codable's default key ignoring.
        if try WorkflowArchiveInspection.containsUnknownFields(original: data, decoded: archive) {
            return .init(archive: nil, readOnlyReason: "流程包含未识别字段，原件完整保留，只读。", originalBytes: data, readOnlyCode: "workflow.readOnly.fields", readOnlyArguments: [:])
        }
        try archive.unpackTextHistory()
        try validateWorkflowArchive(archive, assets: manifest.assets)
        validatedWorkflowRead = .init(pointer: pointer, history: history, diskBytes: diskBytes, bytes: data, assets: manifest.assets, archive: archive)
        return .init(archive: archive)
    }

    /// One bounded, owner-local projection read per refresh. Unknown workflow data stays
    /// read-only and is reported separately from valid ProjectAsset facts.
    public func libraryMetadataSnapshots() throws -> [ProjectAssetMetadataSnapshot] {
        try libraryMetadataSnapshots(assetID: nil, exactReference: nil)
    }

    private func libraryMetadataSnapshots(assetID: UUID?, exactReference: WorkflowAssetReference?) throws -> [ProjectAssetMetadataSnapshot] {
        try checkLocation(); try verifyUnchangedManifest()
        var archive: WorkflowArchive?, issue: String?, issueCode: String?
        var issueArguments: [String: String] = [:]
        do {
            let state = try readWorkflowState(for: manifest)
            archive = state.archive; issue = state.readOnlyReason
            issueCode = state.readOnlyCode; issueArguments = state.readOnlyArguments ?? [:]
        }
        catch { issue = error.localizedDescription; let presentation = WorkflowIssue.presentation(for: error); issueCode = presentation?.code ?? "workflow.stepStatus.failed"; issueArguments = presentation?.arguments ?? ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)] }
        let records = Dictionary(grouping: (archive?.assets ?? []).filter { exactReference == nil || $0.reference == exactReference }, by: { $0.reference.assetID })
        let jobs = Dictionary(manifest.jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var occurrences: [WorkflowAssetReference: [SharedLibraryAssetOccurrence]] = [:]
        for run in archive?.runs ?? [] {
            let calls = run.planCheckpoint?.records.map { ($0.step, Optional($0.address)) }
                ?? run.steps.map { ($0, Optional<WorkflowExecutionAddress>.none) }
            for (step, address) in calls {
                for reference in Set(step.outputs.values.flatMap { value -> [WorkflowAssetReference] in
                    if case .collection(let candidates) = value { return candidates.compactMap(\.asset) }
                    return value.datum?.assetReferences ?? []
                }) {
                    occurrences[reference, default: []].append(.init(runID: run.id, nodeID: step.node.id, stepID: step.id, address: address))
                }
            }
        }
        return manifest.assets.filter { assetID == nil || $0.id == assetID }.map { asset in
            let candidates = records[asset.id] ?? []
            let record = candidates.count == 1 ? candidates[0] : nil
            return .init(project: manifest, asset: asset, record: record, job: asset.jobID.flatMap { jobs[$0] },
                         occurrences: archive == nil ? nil : candidates.flatMap { occurrences[$0.reference] ?? [] },
                         sourceIssue: issue ?? (candidates.count > 1 ? "Multiple recorded versions; choose an exact result." : nil), sourceIssueCode: issue == nil ? (candidates.count > 1 ? "metadata.failure.multipleVersions" : nil) : issueCode, sourceIssueArguments: issueArguments)
        }
    }

    public func assetMetadataSnapshot(id: UUID, reference: WorkflowAssetReference? = nil) throws -> ProjectAssetMetadataSnapshot {
        guard let snapshot = try libraryMetadataSnapshots(assetID: id, exactReference: reference).first else { throw ProjectStoreError.missingAsset }
        if let reference {
            guard reference.projectID == snapshot.projectID, reference.assetID == id else { throw WorkflowIssue("Asset identity mismatch", code: "project.failure.assetIdentityMismatch") }
            guard snapshot.record?.reference == reference else { throw WorkflowIssue(snapshot.sourceIssue ?? "Exact asset version unavailable.", code: snapshot.sourceIssueCode ?? "metadata.failure.versionUnavailable", arguments: snapshot.sourceIssueArguments) }
        }
        return snapshot
    }

    private func editableWorkflow() throws -> WorkflowArchive {
        let state = try workflowState()
        guard let archive = state.archive else { throw WorkflowIssue(state.readOnlyReason ?? "流程只读。", code: state.readOnlyCode ?? "workflow.readOnly.workflow", arguments: state.readOnlyArguments ?? [:]) }
        return archive
    }

    public func initializeAssetCollection() throws -> WorkflowAssetCollection {
        var archive = try editableWorkflow()
        if let value = archive.assetCollection { return value }
        var keys = Set<String>()
        for run in archive.runs {
            for record in run.planCheckpoint?.records ?? [] {
                for (port, output) in record.step.outputs {
                    let source = try WorkflowRuntimeAssetSource.capture(record, port: port)
                    keys.insert(WorkflowLibrarySource.runtime(source).key)
                    for item in try WorkflowAssetContainer.items(in: output) where item.selectable {
                        keys.insert(WorkflowLibrarySource.runtime(try .capture(record, port: port, itemID: item.id)).key)
                    }
                }
            }
        }
        let value = WorkflowAssetCollection(legacyAssetIDs: Set(manifest.assets.map(\.id)), legacyRuntimeKeys: keys)
        archive.assetCollection = value; archive.revision = UUID()
        try commitWorkflow(archive, assets: manifest.assets)
        return value
    }
    public func quickCollectionReceipts() throws -> [WorkflowController.CollectionReceipt] {
        let archive = try editableWorkflow()
        guard let collection = archive.assetCollection else { return [] }
        return (archive.quickCollections ?? []).reversed().compactMap { $0.receipt(in: manifest, collection: collection) }
    }

    func quickCollectionReceipt(_ target: WorkflowController.CollectionTarget) throws -> WorkflowController.CollectionReceipt? {
        let archive = try editableWorkflow()
        guard let collection = archive.assetCollection,
              let record = archive.quickCollections?.first(where: { $0.target == target }) else { return nil }
        return record.receipt(in: manifest, collection: collection)
    }

    #if DEBUG
    static let collectionFault = TaskLocal<(@Sendable (Bool, WorkflowStoreCheckpoint) throws -> Void)?>(wrappedValue: nil)
    #endif

    private func commitCollection(_ archive: WorkflowArchive, assets: [ProjectAsset],
                                  item: QuickCollectionRecord, registering: Bool) throws {
        let checkpoint: @Sendable (WorkflowStoreCheckpoint) throws -> Void = { point in
            #if DEBUG
            try Self.collectionFault.get()?(registering, point)
            #endif
            if case .beforeManifest = point { try Task.checkCancellation() }
        }
        do {
            try commitWorkflow(archive, assets: assets, verifyingCollection: item.destination, checkpoint: checkpoint)
        } catch {
            // Reconcile only our renamed manifest. editableWorkflow verifies the
            // exact pending bytes, retries directory sync and verifies the snapshot.
            guard pendingManifest != nil else { throw error }
            let actual = try editableWorkflow()
            guard actual.revision == archive.revision, actual.quickCollections?.contains(item) == true,
                  actual.assetCollection?.contains(.asset(item.destination)) == item.saved else { throw error }
            // A saved registration must finish the controller's normal Undo path.
            // A retained copy stops here, before any further metadata mutation.
            if !item.saved { throw error }
        }
    }

    /// No access to the source project. Check the full local dependency closure,
    /// including each file digest, before finishing a retained operation.
    func retainedCollectionDestination(_ target: WorkflowController.CollectionTarget) throws -> WorkflowAssetReference {
        let archive = try editableWorkflow()
        guard target.instanceID == manifest.effectiveInstanceID, target.name == manifest.name,
              let item = archive.quickCollections?.first(where: { $0.target == target }), !item.saved,
              archive.assetCollection?.contains(.asset(item.destination)) == false else {
            throw WorkflowIssue("Unknown collection operation.", code: "container.issue.targetChanged")
        }
        var pending = [item.destination], checked = Set<WorkflowAssetReference>()
        while let ref = pending.popLast() {
            try Task.checkCancellation()
            guard checked.insert(ref).inserted else { continue }
            guard checked.count <= 128, let record = archive.assets.first(where: { $0.reference == ref }) else {
                throw WorkflowIssue("Invalid collection dependencies.", code: "project.failure.assetSourceCopyScopeExceeded")
            }
            _ = try workflowData(ref)
            pending.append(contentsOf: record.parents)
        }
        return item.destination
    }

    public func setAssetCollection(_ sources: [WorkflowLibrarySource], collected: Bool,
                                   expected: WorkflowAssetCollection) throws -> WorkflowAssetCollection {
        try setAssetCollection(sources, collected: collected, expected: expected, collecting: nil)
    }

    func setAssetCollection(_ sources: [WorkflowLibrarySource], collected: Bool,
                            expected: WorkflowAssetCollection, collecting target: WorkflowController.CollectionTarget?) throws -> WorkflowAssetCollection {
        var archive = try editableWorkflow()
        guard archive.assetCollection == expected else { throw WorkflowIssue("Asset library changed before saving.", code: "project.failure.assetLibraryChangedBeforeSave") }
        for source in sources {
            try validateCollectionSource(source, archive: archive)
            if case .runtime(let runtime) = source { try runtime.validateForCollection(in: archive.runs) }
        }
        var next = expected; try next.set(sources, collected: collected)
        if let target {
            guard collected, sources.count == 1, case .asset(let ref) = sources[0],
                  target.instanceID == manifest.effectiveInstanceID, target.name == manifest.name,
                  let asset = archive.assets.first(where: { $0.reference == ref }) else {
                throw WorkflowIssue("Collection target changed.", code: "container.issue.targetChanged")
            }
            let item = QuickCollectionRecord(target: target, destination: ref, saved: true)
            let previous = archive.quickCollections?.first { $0.destination == ref }
            guard item.matches(asset),
                  target.sourceInstanceID == target.instanceID || previous?.target == target,
                  previous?.target != target || previous?.saved != true || expected.contains(.asset(ref)) else {
                throw WorkflowIssue("Stale collection operation.", code: "container.issue.targetChanged")
            }
            if previous != item {
                archive.quickCollections = (archive.quickCollections ?? []).filter { $0.destination != ref } + [item]
            } else if next == expected { return next }
        } else if next == expected { return next }
        // Other library actions can also complete registration. Undo then hides
        // the saved receipt instead of resurrecting an obsolete pending action.
        if let items = archive.quickCollections {
            archive.quickCollections = items.map { item in
                var updated = item
                if next.contains(.asset(item.destination)) { updated.saved = true }
                return updated
            }
        }
        try Task.checkCancellation()
        archive.assetCollection = next; archive.revision = UUID()
        if let target, let item = archive.quickCollections?.first(where: { $0.target == target }) {
            try commitCollection(archive, assets: manifest.assets, item: item, registering: true)
        } else {
            try commitWorkflow(archive, assets: manifest.assets)
        }
        return next
    }
    public func replaceAssetCollection(_ value: WorkflowAssetCollection, expected: WorkflowAssetCollection) throws {
        var archive = try editableWorkflow()
        guard archive.assetCollection == expected, value.legacyAssetIDs == expected.legacyAssetIDs,
              value.legacyRuntimeKeys == expected.legacyRuntimeKeys else { throw WorkflowIssue("Asset library changed before Undo.", code: "project.failure.assetLibraryChangedBeforeUndo") }
        archive.assetCollection = value; archive.revision = UUID()
        try commitWorkflow(archive, assets: manifest.assets)
    }
    private func validateCollectionSource(_ source: WorkflowLibrarySource, archive: WorkflowArchive) throws {
        switch source {
        case .asset(let reference):
            guard reference.projectID == manifest.id, archive.assets.contains(where: { $0.reference == reference }),
                  manifest.assets.contains(where: { $0.id == reference.assetID }) else { throw WorkflowIssue("Collection asset version is unavailable.", code: "project.failure.collectionAssetVersionUnavailable") }
        case .runtime(let source): _ = try source.resolve(in: archive.runs)
        }
    }

    /// Draft configuration and execution history are saved together; Store retains all published asset records.
    public func saveWorkflow(graphs: [WorkflowGraph], runs: [WorkflowRun], expectedRevision: UUID, tools: [WorkflowToolDefinition]? = nil, batchStages: [WorkflowBatchStage]? = nil, containerSubmissions: [WorkflowContainerSubmission]? = nil, collectionRequests: [WorkflowAssetCollectionRequest]? = nil) throws -> WorkflowArchive {
        var archive = try workflowCandidate(graphs: graphs, runs: runs, expectedRevision: expectedRevision,
            tools: tools, batchStages: batchStages, containerSubmissions: containerSubmissions, collectionRequests: collectionRequests)
        // workflowCandidate has already verified the manifest, the expected
        // revision and the snapshot on disk. Compare actual encoded bytes too:
        // Swift String equality alone would lose Unicode normalization edits.
        if let current = validatedWorkflowRead, current.pointer == manifest.workflowSnapshot,
           current.archive == archive, try Self.workflowBytes(archive) == current.bytes {
            return current.archive
        }
        archive.revision = UUID()
        try commitWorkflow(archive, assets: manifest.assets)
        return archive
    }

    private func workflowCandidate(graphs: [WorkflowGraph], runs: [WorkflowRun], expectedRevision: UUID?, tools: [WorkflowToolDefinition]? = nil, batchStages: [WorkflowBatchStage]? = nil, containerSubmissions: [WorkflowContainerSubmission]? = nil, collectionRequests: [WorkflowAssetCollectionRequest]? = nil) throws -> WorkflowArchive {
        var archive = try editableWorkflow()
        guard expectedRevision == nil || archive.revision == expectedRevision else { throw WorkflowIssue("流程已被另一操作修改，请重新读取后保存。", code: "project.failure.workflowChangedBeforeSave") }
        archive.graphs = graphs; archive.runs = runs
        if let tools, !tools.isEmpty || archive.tools != nil { archive.tools = tools }
        if let batchStages { archive.batchStages = batchStages }
        if let containerSubmissions { archive.containerSubmissions = containerSubmissions }
        if let collectionRequests { archive.collectionRequests = collectionRequests }
        if archive.containerSubmissions != nil || archive.assetCollection != nil || archive.collectionRequests != nil { archive.version = 4 }
        else if archive.batchStages != nil || archive.runs.contains(where: { $0.batchParent != nil }) { archive.version = 3 }
        else if archive.requiresLanguageVersion { archive.version = 2 }
        return archive
    }

    func checkWorkflowCapacity(graphs: [WorkflowGraph], runs: [WorkflowRun], projected: [WorkflowRun], tools: [WorkflowToolDefinition],
                               batchStages: [WorkflowBatchStage], submissions: [WorkflowContainerSubmission],
                               requests: [WorkflowAssetCollectionRequest]) throws {
        var archive = try workflowCandidate(graphs: graphs, runs: runs, expectedRevision: nil, tools: tools,
            batchStages: batchStages.isEmpty ? nil : batchStages, containerSubmissions: submissions.isEmpty ? nil : submissions,
            collectionRequests: requests.isEmpty ? nil : requests)
        try Self.validateWorkflowLimits(archive)
        // Synthetic pending records are for byte accounting only. Validating
        // them as completed history would invalidate a child's parent digest.
        archive.runs = projected
        // Leave a small terminal checkpoint (status, timestamps and asset
        // pointers) without consuming the margin when actually saving it.
        _ = try Self.workflowBytes(archive, reserve: 4096)
    }

    nonisolated static func validateWorkflowLimits(_ archive: WorkflowArchive) throws {
        guard WorkflowArchive.supportedVersions.contains(archive.version), archive.graphs.count <= ProjectStorageBudget.graphs,
              archive.runs.count <= ProjectStorageBudget.workflowRuns,
              archive.assets.count <= ProjectStorageBudget.assets, Set(archive.graphs.map(\.id)).count == archive.graphs.count,
              Set(archive.runs.map(\.id)).count == archive.runs.count,
              Set(archive.assets.map { $0.reference.assetID }).count == archive.assets.count else {
            throw WorkflowIssue("流程数量、版本或身份不合法；请另存项目或检查数据。", code: "project.failure.workflowCountVersionOrIdentityInvalid")
        }
        try WorkflowArchiveInspection.validateStructure(archive)
    }

    private func validateWorkflowArchive(_ archive: WorkflowArchive, assets: [ProjectAsset]) throws {
        try Self.validateWorkflowLimits(archive)
        // Each retained source used to scan the whole library twice. These indexes
        // live only for validation of this exact immutable candidate.
        let refs = Set(archive.assets.map(\.reference))
        let registered = Set(manifest.assets.map(\.id))
        let runs = Dictionary(uniqueKeysWithValues: archive.runs.map { ($0.id, $0) })
        func validateSource(_ source: WorkflowLibrarySource) throws {
            switch source {
            case .asset(let ref):
                guard ref.projectID == manifest.id, refs.contains(ref), registered.contains(ref.assetID) else {
                    throw WorkflowIssue("Collection asset version is unavailable.", code: "project.failure.collectionAssetVersionUnavailable")
                }
            case .runtime(let value):
                _ = try value.resolve(in: runs[value.call.address.runID].map { [$0] } ?? [])
            }
        }
        if let collection = archive.assetCollection {
            guard archive.version >= 4, collection.included.count + collection.excluded.count <= ProjectStorageBudget.assets,
                  collection.retained.count <= ProjectStorageBudget.assets,
                  collection.legacyAssetIDs.count <= ProjectStorageBudget.assets,
                  collection.legacyRuntimeKeys.count <= ProjectStorageBudget.assets,
                  collection.excluded.allSatisfy({ key in
                      (key.hasPrefix("asset:") && UUID(uuidString: String(key.dropFirst(6))) != nil) ||
                      (key.hasPrefix("value:") && PitchSourceIdentity.isDigest(String(key.dropFirst(6))))
                  }),
                  Set(collection.included.keys).isDisjoint(with: collection.excluded),
                  collection.included.allSatisfy({ collection.retained[$0.key] == $0.value }) else { throw WorkflowIssue("Invalid asset collection metadata.", code: "project.failure.assetCollectionMetadataInvalid") }
            for (key, source) in collection.retained {
                guard key == source.key else { throw WorkflowIssue("Asset collection identity mismatch.", code: "project.failure.assetCollectionIdentityMismatch") }
                try validateSource(source)
            }
        }

        if let requests = archive.collectionRequests {
            guard archive.version >= 4, requests.filter({ $0.manualID != nil && !$0.completed }).count <= 256,
                  requests.filter({ $0.manualID != nil && $0.completed }).count <= 128,
                  requests.count <= archive.runs.reduce(0, { $0 + ($1.planCheckpoint?.records.count ?? 0) }) + 384,
                  Set(requests.compactMap { $0.origin?.stepID }).count == requests.filter { $0.origin != nil }.count, Set(requests.map(\.id)).count == requests.count else { throw WorkflowIssue("Invalid collection requests.", code: "project.failure.collectionRequestsInvalid") }
            for request in requests {
                guard request.owner.projectID == manifest.id, PitchSourceIdentity.isDigest(request.id), !request.sources.isEmpty,
                      request.sources.count <= 4096, Set(request.sources.map(\.key)).count == request.sources.count else { throw WorkflowIssue("Collection request identity mismatch.", code: "project.failure.collectionRequestIdentityMismatch") }
                if let origin = request.origin {
                    guard request.manualID == nil,
                          let record = runs[origin.address.runID]?.planCheckpoint?.records.first(where: { $0.id == origin.stepID && $0.address == origin.address }),
                          let expected = try WorkflowAssetCollectionRequest.event(record, previous: nil, owner: request.owner),
                          request.id == expected.id, request.sources == expected.sources, request.folderID == expected.folderID, request.tagIDs == expected.tagIDs else { throw WorkflowIssue("Collection request differs from its frozen origin.", code: "project.failure.collectionRequestFrozenOriginMismatch") }
                } else {
                    guard let manualID = request.manualID,
                          request.id == (try WorkflowAssetCollectionRequest(trigger: "manual:" + manualID.uuidString, owner: request.owner, sources: request.sources, folderID: request.folderID, manualID: manualID)).id else { throw WorkflowIssue("Manual collection identity mismatch.", code: "project.failure.manualCollectionIdentityMismatch") }
                }
                for source in request.sources { try validateSource(source) }
            }
        }

        if let items = archive.quickCollections {
            let records = Dictionary(archive.assets.map { ($0.reference, $0) }, uniquingKeysWith: { first, _ in first })
            guard archive.version >= 4, archive.assetCollection != nil, items.count <= ProjectStorageBudget.assets,
                  Set(items.map { $0.target.operationID }).count == items.count,
                  Set(items.map(\.destination)).count == items.count,
                  items.allSatisfy({ item in
                      guard let record = records[item.destination] else { return false }
                      return item.matches(record) && (item.saved || item.target.sourceInstanceID != item.target.instanceID)
                  }) else {
                throw WorkflowIssue("Invalid collection receipt.", code: "project.failure.assetCollectionMetadataInvalid")
            }
        }
        let known = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        for record in archive.assets {
            let ref = record.reference
            guard ref.projectID == manifest.id, let format = WorkflowMediaFormat.descriptor(known[ref.assetID]?.mediaType ?? ""), ref.kind == format.kind,
                  PitchSourceIdentity.isDigest(ref.sha256), let asset = known[ref.assetID],
                  asset.mediaType == known[ref.assetID]?.mediaType else {
                throw WorkflowIssue("流程资产身份或媒体类型不合法。", code: "project.failure.workflowAssetIdentityOrTypeInvalid")
            }
            // Imported video has no generation recipe. Recheck recorded output
            // contracts without requiring the original model installation.
            if let metadata = asset.metadata.video, let request = record.request,
               case .video(let video) = request.input {
                try metadata.validate(matching: video)
            }
            if let metadata = asset.metadata.audio, asset.relativePath.hasPrefix("WorkflowAssets/") {
                var policy: AudioInspectionPolicy = asset.role == .original ? .workflowOriginal : .generated
                if let request = record.request, case .audio(let audio) = request.input, audio.ace != nil {
                    try ProjectFiles.validateCurrentAudioProfile(audio)
                    guard metadata.origin == .modelGenerated, metadata.format.container == .wav,
                          metadata.format.sampleRate == 48_000, metadata.format.channelCount == 2,
                          metadata.format.bitDepth == 32, metadata.format.floatingPoint,
                          metadata.format.frameCount == (try ProjectFiles.expectedWorkflowAudioFrames(audio, details: record.metadata)) else {
                        throw WorkflowIssue("ACE保存记录与媒体规格不一致。", code: "project.failure.aceSavedMediaSpecificationsMismatch")
                    }
                    policy = .aceGenerated
                }
                try ProjectFiles.validateAudioFormat(metadata.format, policy: policy)
            }
        }
        func validateRef(_ ref: WorkflowAssetReference) throws {
            guard refs.contains(ref) else { throw WorkflowIssue("流程引用不属于本项目的已发布版本。", code: "project.failure.workflowReferenceNotPublishedInProject") }
        }
        func validateValue(_ value: WorkflowValue) throws {
            switch value {
            case .asset(let ref): try validateRef(ref)
            case .collection(let items):
                guard items.count <= 8, Set(items.map(\.id)).count == items.count else { throw WorkflowIssue("候选集合身份或数量无效。", code: "project.failure.candidateCollectionIdentityOrCountInvalid") }
                for item in items { if let ref = item.asset { try validateRef(ref) } }
            case .data(let datum):
                try datum.validate()
                for ref in datum.assetReferences { try validateRef(ref) }
            case .receipt(let receipt):
                guard receipt.names.count == receipt.hashes.count else { throw WorkflowIssue("导出回执无效。", code: "project.failure.exportReceiptInvalid") }
            }
        }
        for record in archive.assets { for parent in record.parents { try validateRef(parent) } }
        // Exact references are durable graph data, not a best-effort preview hint.
        // Cache only for this validation call; changes never reuse prior digests.
        var resolvedSources: [String: WorkflowValue] = [:]
        func validateSources(_ node: WorkflowNode) throws {
            if let sources = node.librarySources {
                guard node.operationID == WorkflowAssetContainer.sourceID, !sources.isEmpty,
                      sources.count <= 64, Set(sources.map(\.key)).count == sources.count else { throw WorkflowIssue("Invalid source container references.", code: "project.failure.sourceContainerReferencesInvalid") }
                let values = try sources.map { source -> WorkflowValue in
                    if let cached = resolvedSources[source.key] { return cached }
                    try validateSource(source)
                    let value = try WorkflowAssetContainer.sourceValues([source], runs: archive.runs)[0]
                    resolvedSources[source.key] = value; return value
                }
                let output = WorkflowAssetContainer.sourceOutput(sources, values: values)
                guard node.parameters["kind"]?.string == (output?.kind.rawValue ?? "mixed"),
                      node.dataConfiguration?.schema == output?.datum?.schema else { throw WorkflowIssue("Source container type differs from its exact saved values.", code: "project.failure.sourceContainerTypeMismatch") }
            }
            switch node.control {
            case .branch(_, let yes, let no): for child in yes.nodes + no.nodes { try validateSources(child) }
            case .map(let body, _), .loop(let body, _, _, _): for child in body.nodes { try validateSources(child) }
            default: break
            }
        }

        for graph in archive.graphs + archive.runs.map(\.graph) + (archive.tools ?? []).map(\.graph) {
            // Missing values in editable drafts are allowed; topology and identity must remain valid.
            try WorkflowRegistry.standard.validate(graph, tools: archive.tools ?? [])
            for node in graph.nodes { try validateSources(node) }
            for ref in try WorkflowCheckpointValidation.assetReferences(in: graph) { try validateRef(ref) }
        }
        try WorkflowArchiveInspection.validateScopeHistory(archive.runs, tools: archive.tools ?? [])
        for run in archive.runs {
            guard run.graph.nodes.contains(where: { $0.id == run.targetNodeID }),
                  Set(run.steps.map(\.id)).count == run.steps.count else { throw WorkflowIssue("流程运行快照无效。", code: "project.failure.workflowRunSnapshotInvalid") }
            // validateScopeHistory above validates each run and its source once
            // against this exact archive; assets and publication checks stay below.
            if let checkpoint = run.planCheckpoint {
                for record in checkpoint.records { try validateSources(record.step.node) }
                for ref in try WorkflowCheckpointValidation.assetReferences(in: checkpoint) { try validateRef(ref) }
            }
            for step in run.steps {
                if run.planCheckpoint == nil {
                    guard run.graph.nodes.contains(step.node) else { throw WorkflowIssue("步骤不属于运行快照。", code: "project.failure.stepOutsideRunSnapshot") }
                }
                for v in Array(step.inputs.values) + Array(step.outputs.values) { try validateValue(v) }
                if let decision = step.decision {
                    guard decision.waitingStepID == step.id else { throw WorkflowIssue("人工决定不属于此等待点。", code: "project.failure.humanDecisionWaitingPointMismatch") }
                    if let ref = decision.output { try validateRef(ref) }
                    if let value = decision.typedOutput { try validateValue(value) }
                }
            }
        }
    }

    nonisolated static func workflowBytes(_ archive: WorkflowArchive, reserve: Int = 0) throws -> Data {
        return try checkedWorkflowBytes(archive.packingTextHistory(), reserve: reserve)
    }

    private nonisolated static func checkedWorkflowBytes(_ archive: WorkflowArchive, reserve: Int) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(archive)
        let limit = ProjectStorageBudget.workflowLimit(runs: archive.runs.count, graphs: archive.graphs.count,
                                                        assets: archive.assets.count)
        guard reserve >= 0, reserve <= limit, data.count <= limit - reserve,
              ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalProjectBytes) else {
            throw WorkflowIssue("流程快照超过 32 MiB；未覆盖原记录。", code: "project.failure.workflowSnapshotSizeLimit")
        }
        return data
    }

    /// Local-only publisher evidence. A restored package cannot bring its own
    /// authority to discard files. Bounded, disposable, and scoped to this installation.
    private func historyLedger(_ directory: Int32) throws -> URL {
        var root = stat(), folder = stat()
        guard fstat(rootFD, &root) == 0, fstat(directory, &folder) == 0 else { throw ProjectFiles.error() }
        let binding = "\(manifest.id):\(manifest.effectiveInstanceID):\(root.st_dev):\(root.st_ino):\(folder.st_dev):\(folder.st_ino)"
        let base: URL
        #if DEBUG
        if let qa = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] {
            base = URL(fileURLWithPath: qa, isDirectory: true)
        } else {
            base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        }
        #else
        base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        #endif
        let cache = base.appendingPathComponent("D/WorkflowReceipts-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        return cache.appendingPathComponent(Self.workflowHash(Data(binding.utf8)) + ".json")
    }

    private func ledgerEntries(_ url: URL) throws -> [OwnedWorkflowSnapshot] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let fd = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(fd) }
        try Self.requireExternalParent(fd, outside: rootFD)
        let data = try ProjectFiles.read(relative: url.lastPathComponent, in: fd, limit: 4 * 1024 * 1024)
        let items = try JSONDecoder().decode([OwnedWorkflowSnapshot].self, from: data)
        guard items.count <= 8192, Set(items.map { $0.pointer.generation }).count == items.count else {
            throw ProjectStoreError.externalModification
        }
        return items
    }

    private func saveLedger(_ entries: [OwnedWorkflowSnapshot], to url: URL) throws {
        let data = try JSONEncoder().encode(entries.suffix(8192))
        guard data.count <= 4 * 1024 * 1024 else { throw ProjectStoreError.externalModification }
        let path = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
        defer { Darwin.close(path) }
        let fd = openat(path, ".", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
        guard fd >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(fd) }
        try Self.requireExternalParent(fd, outside: rootFD)
        let replacesReceipt = FileManager.default.fileExists(atPath: url.path)
        try ProjectFiles.publish(in: fd, name: url.lastPathComponent, replacing: replacesReceipt) { file in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: file) }
        }
    }

    private func trackWorkflowCommit(_ pointer: WorkflowSnapshotPointer, written: AssetFileFingerprint?,
                                     previous: WorkflowSnapshotPointer?, directory: Int32) {
        guard !isTemporaryChatStorage, let written, manifest.workflowSnapshot == pointer,
              let url = try? historyLedger(directory), var entries = try? ledgerEntries(url) else { return }
        var info = stat()
        guard fstatat(directory, pointer.generation.uuidString + ".json", &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_ino == written.inode, info.st_dev == written.device,
              info.st_size == pointer.byteCount else { return }
        if entries.last?.pointer != previous { entries = [] }
        entries.append(.init(pointer: pointer, identity: .init(info), seed: entries.isEmpty))
        try? saveLedger(entries, to: url)
    }

    // macOS may give every newly created file system provenance. It is not
    // portable user data. A Finder tag, resource fork or any other attribute
    // makes the old snapshot ineligible for byte-only archiving.
    private func plainSnapshot(_ descriptor: Int32) -> Bool {
        var list = [UInt8](repeating: 0, count: 256)
        let n = list.withUnsafeMutableBytes { raw in
            flistxattr(descriptor, raw.baseAddress?.assumingMemoryBound(to: CChar.self), raw.count, 0)
        }
        return n == 0 || (n > 0 && Array(list.prefix(n)) == Array("com.apple.provenance\0".utf8))
    }

    private func historySelection(_ directory: Int32) throws -> (URL, [OwnedWorkflowSnapshot], [OwnedWorkflowSnapshot]) {
        try Task.checkCancellation()
        try checkLocation()
        try verifyUnchangedManifest()
        var held = stat(), current = stat()
        guard !isClosed, !isTemporaryChatStorage, pendingManifest == nil, chatPendingBytes == nil,
              quickPendingPublication == nil, fstat(lockFD, &held) == 0, held.st_nlink == 1,
              fstatat(rootFD, ".project.lock", &current, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_ino == current.st_ino, held.st_dev == current.st_dev,
              fstat(directory, &held) == 0, fstatat(rootFD, "Workflows", &current, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_ino == current.st_ino, held.st_dev == current.st_dev else { throw ProjectStoreError.externalModification }
        let url = try historyLedger(directory)
        let all = try ledgerEntries(url)
        guard all.count > 2, all.last?.pointer == manifest.workflowSnapshot else { return (url, all, []) }
        var protected = Set<UUID>()
        var assets = manifest.assets
        let listing = openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard listing >= 0 else { throw ProjectFiles.error() }
        defer { Darwin.close(listing) }
        for name in try ProjectFiles.directoryNames(listing) where name.hasPrefix("project.v") && name.hasSuffix(".backup.json") {
            let bytes = try ProjectFiles.read(relative: name, in: rootFD, limit: 32 * 1024 * 1024)
            let old = try JSONDecoder().decode(ProjectManifest.self, from: bytes)
            if let prior = old.workflowSnapshot { protected.insert(prior.generation) }
            assets += old.assets
        }
        let paths = Set(assets.map { $0.relativePath.lowercased() })
        let links = assets.flatMap { $0.fileLocations?.locations ?? [] }
        func valid(_ item: OwnedWorkflowSnapshot, requirePlain: Bool) -> Bool {
            let pointer = item.pointer
            guard (1...ProjectStorageBudget.workflowBytes).contains(pointer.byteCount),
                  let file = try? ProjectFiles.openRelativeFile(pointer.generation.uuidString + ".json", in: directory) else { return false }
            defer { Darwin.close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, item.identity == AssetFileFingerprint(info),
                  !requirePlain || plainSnapshot(file),
                  let bytes = try? ProjectFiles.read(relative: pointer.relativePath, in: rootFD, limit: pointer.byteCount),
                  bytes.count == pointer.byteCount else { return false }
            return Self.workflowHash(bytes) == pointer.sha256
        }
        guard all.suffix(2).allSatisfy({ valid($0, requirePlain: false) }) else { throw ProjectStoreError.externalModification }
        var selected = [OwnedWorkflowSnapshot](), bytes = 0
        for item in all.dropLast(2) {
            try Task.checkCancellation()
            let pointer = item.pointer
            let path = rootURL.appendingPathComponent(pointer.relativePath).standardizedFileURL.path.lowercased()
            guard !item.seed, !protected.contains(pointer.generation), !paths.contains(pointer.relativePath.lowercased()),
                  !links.contains(where: { location in
                      location.url?.standardizedFileURL.path.lowercased() == path ||
                      (location.fingerprint?.device == item.identity.device && location.fingerprint?.inode == item.identity.inode)
                  }), valid(item, requirePlain: true) else { continue }
            if selected.count >= 256 || bytes + pointer.byteCount > 512 * 1024 * 1024 { break }
            selected.append(item)
            bytes += pointer.byteCount
        }
        return (url, all, selected)
    }

    private func workflowHistoryInputs(_ bytes: Data) throws -> [ProjectBackupInput] {
        var entries = [ProjectBackupInput]()
        let base = rootURL
        _ = try WorkflowHistory.read(bytes, in: rootFD) { path, hash, count in
            entries.append(.init(relativePath: path, sourceURL: base.appendingPathComponent(path),
                                 data: nil, sha256: hash, byteCount: UInt64(count)))
        }
        return entries
    }

    /// The UI first asks for a dedicated destination. No file is retired by making a backup.
    public func archiveEarlierSnapshots(at destination: URL) async throws -> HistoryArchive? {
        guard manifest.workflowSnapshot != nil else { return nil }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try Self.requireExternalParent(parent, outside: rootFD)
        let dir = try ProjectFiles.openRelativeDirectory("Workflows", in: rootFD)
        defer { Darwin.close(dir) }
        let (ledger, _, selected) = try historySelection(dir)
        guard !selected.isEmpty, let generation = manifest.workflowSnapshot else { return nil }
        let plan = try backupPlan()
        var extra = selected.map { item in
            ProjectBackupInput(relativePath: item.pointer.relativePath, sourceURL: rootURL.appendingPathComponent(item.pointer.relativePath),
                               data: nil, sha256: item.pointer.sha256, byteCount: UInt64(item.pointer.byteCount))
        }
        var included = Set(plan.files.map(\.relativePath))
        for item in selected {
            let pointer = item.pointer
            let raw = try ProjectFiles.read(relative: pointer.relativePath, in: rootFD, limit: pointer.byteCount)
            guard Self.workflowHash(raw) == pointer.sha256 else { throw ProjectStoreError.externalModification }
            for segment in try workflowHistoryInputs(raw) where included.insert(segment.relativePath).inserted {
                extra.append(segment)
            }
        }
        let recovery = ProjectBackupPlan(projectID: plan.projectID, revision: plan.revision, files: plan.files + extra,
                                         modelDependencies: plan.modelDependencies, missing: plan.missing)
        let receipt = try await ProjectBackup.create(recovery, at: destination, allowIncomplete: false)
        try await ProjectBackup.verifyRecovery(at: destination, id: receipt.id, plan: recovery)
        return HistoryArchive(backup: receipt, bytes: selected.reduce(0) { $0 + $1.pointer.byteCount },
            owner: archiveOwner, targets: selected, plan: recovery, generation: generation, ledger: ledger.lastPathComponent)
    }

    /// No actor suspension between the final check and retirement. Move a leaf into
    /// an exclusive private directory, then check the captured identity again.
    public func retireArchivedSnapshots(_ ticket: HistoryArchive) async throws -> Int {
        guard ticket.owner == archiveOwner else { throw ProjectStoreError.externalModification }
        let seal = try await ProjectBackup.verifyRecovery(at: ticket.backup.directory, id: ticket.backup.id, plan: ticket.plan)
        try checkLocation()
        let base = try ProjectFiles.regularFingerprint(Self.manifestFilename, in: rootFD)
        let dir = try ProjectFiles.openRelativeDirectory("Workflows", in: rootFD)
        defer { Darwin.close(dir) }
        let (ledger, all, selected) = try historySelection(dir)
        guard ledger.lastPathComponent == ticket.ledger, manifest.revision == ticket.plan.revision,
              manifest.workflowSnapshot == ticket.generation, selected == ticket.targets else { throw ProjectStoreError.externalModification }
        let destination = try ProjectFiles.openDirectory(ticket.backup.directory)
        defer { Darwin.close(destination) }
        try Self.requireExternalParent(destination, outside: rootFD)
        let container = ".retire-" + UUID().uuidString
        guard mkdirat(dir, container, 0o700) == 0 else { throw ProjectFiles.error() }
        let stage = try ProjectFiles.openRelativeDirectory(container, in: dir)
        defer {
            if ProjectFiles.matchesDirectory(stage, named: container, in: dir) {
                _ = unlinkat(dir, container, AT_REMOVEDIR)
            }
            Darwin.close(stage)
        }
        // Recovery verification and per-file hashing may be slow. Recheck the
        // authority to retire before each move and again before the unlink.
        func requireRetirementAuthority() throws {
            try checkLocation()
            var held = stat(), named = stat()
            guard try ProjectFiles.regularFingerprint(Self.manifestFilename, in: rootFD) == base,
                  fstat(lockFD, &held) == 0, held.st_nlink == 1,
                  fstatat(rootFD, ".project.lock", &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino,
                  ProjectFiles.matchesDirectory(dir, named: "Workflows", in: rootFD),
                  ProjectFiles.matchesDirectory(stage, named: container, in: dir) else {
                throw ProjectStoreError.externalModification
            }
        }
        var count = 0
        for item in selected {
            try Task.checkCancellation()
            try requireRetirementAuthority()
            let file = item.pointer.generation.uuidString + ".json"
            var info = stat()
            guard fstatat(dir, file, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_nlink == 1,
                  AssetFileFingerprint(info) == item.identity,
                  renameatx_np(dir, file, stage, file, UInt32(RENAME_EXCL)) == 0 else { return count }
            do {
                let fd = try ProjectFiles.openRelativeFile(file, in: stage)
                defer { Darwin.close(fd) }
                guard fstat(fd, &info) == 0, info.st_dev == item.identity.device, info.st_ino == item.identity.inode,
                      plainSnapshot(fd),
                      try Self.workflowHash(ProjectFiles.read(relative: file, in: stage, limit: item.pointer.byteCount)) == item.pointer.sha256 else {
                    throw ProjectStoreError.externalModification
                }
                let captured = AssetFileFingerprint(info)
                try ProjectBackup.requireArchived(item.pointer, at: ticket.backup.directory, seal: seal)
                try Task.checkCancellation()
                try requireRetirementAuthority()
                guard fstatat(stage, file, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_nlink == 1,
                      captured == AssetFileFingerprint(info), unlinkat(stage, file, 0) == 0 else { throw ProjectStoreError.externalModification }
            } catch {
                // Do not move a foreign replacement back under the tracked name.
                guard fstatat(stage, file, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == item.identity.device, info.st_ino == item.identity.inode else {
                    throw ProjectStoreError.externalModification
                }
                guard renameatx_np(stage, file, dir, file, UInt32(RENAME_EXCL)) == 0,
                      fsync(stage) == 0, fsync(dir) == 0 else { throw ProjectFiles.error() }
                return count
            }
            guard fsync(stage) == 0, fsync(dir) == 0 else { throw ProjectFiles.error() }
            count += 1
        }
        let done = Set(selected.map { $0.pointer.generation })
        try saveLedger(all.filter { !done.contains($0.pointer.generation) }, to: ledger)
        return count
    }

    private func commitWorkflow(_ archive: WorkflowArchive, assets: [ProjectAsset],
                                verifyingCollection destination: WorkflowAssetReference? = nil,
                                checkpoint: (@Sendable (WorkflowStoreCheckpoint) throws -> Void)? = nil) throws {
        var archive = archive
        if archive.containerSubmissions != nil || archive.assetCollection != nil || archive.collectionRequests != nil { archive.version = 4 }
        else if archive.batchStages != nil || archive.runs.contains(where: { $0.batchParent != nil }) { archive.version = 3 }
        else if archive.requiresLanguageVersion { archive.version = 2 }
        try validateWorkflowArchive(archive, assets: assets)
        archive = try archive.packingTextHistory()
        let full = try Self.checkedWorkflowBytes(archive, reserve: 0)
        let data: Data, history: WorkflowHistory?
        if isTemporaryChatStorage { data = full; history = nil }
        else { (data, history) = try WorkflowHistory.publish(archive, encoded: full, in: rootFD,
                                                            prior: validatedWorkflowRead?.history) }
        try archive.unpackTextHistory()
        let pointer = WorkflowSnapshotPointer(generation: UUID(), byteCount: data.count, sha256: Self.workflowHash(data))
        let directory = try ProjectFiles.openOrCreateDirectory("Workflows", in: rootFD)
        defer { Darwin.close(directory) }
        var written: AssetFileFingerprint?
        try ProjectFiles.publish(in: directory, name: "\(pointer.generation.uuidString).json", replacing: false) { fd in
            try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
            if isTemporaryChatStorage { ChatTemporaryStorage.markTemporaryFile(fd, in: directory, bytes: data) }
            var info = stat()
            if fstat(fd, &info) == 0 { written = AssetFileFingerprint(info) }
        }
        try checkpoint?(.snapshotDurable)
        let previous = manifest.workflowSnapshot
        var candidate = manifest; candidate.workflowSnapshot = pointer; candidate.assets = assets
        try checkpoint?(.beforeManifest)
        // Registration is a second commit. Its dependency closure can already be
        // in the manifest and must still match the precise retained versions.
        var verify = [UUID: WorkflowAssetReference]()
        if assets.count > manifest.assets.count {
            let known = Set(manifest.assets.map(\.id))
            for asset in assets where !known.contains(asset.id) {
                guard let ref = archive.assets.first(where: { $0.reference.assetID == asset.id })?.reference else {
                    throw ProjectStoreError.externalModification
                }
                verify[asset.id] = ref
            }
        }
        if let destination {
            var queue = [destination], visited = Set<WorkflowAssetReference>()
            while let ref = queue.popLast() {
                guard visited.insert(ref).inserted else { continue }
                guard visited.count <= 128, let record = archive.assets.first(where: { $0.reference == ref }),
                      verify[ref.assetID].map({ $0 == ref }) ?? true else {
                    throw ProjectStoreError.externalModification
                }
                verify[ref.assetID] = ref
                queue.append(contentsOf: record.parents)
            }
        }
        try commit(candidate, beforeRename: {
            for (id, reference) in verify {
                if destination != nil { try Task.checkCancellation() }
                guard let asset = assets.first(where: { $0.id == id }),
                      let format = WorkflowMediaFormat.descriptor(asset.mediaType),
                      Self.workflowHash(try readAssetData(asset, limit: format.maximumBytes)) == reference.sha256 else {
                    throw ProjectStoreError.externalModification
                }
            }
            // Equal content can satisfy the pointer even across a replacement.
            // Only the original writer identity below can authorize retirement.
            let name = pointer.generation.uuidString + ".json"
            let observed = try ProjectFiles.regularFingerprint(name, in: directory)
            try history?.verify(in: rootFD)
            guard try ProjectFiles.read(relative: name, in: directory, limit: data.count) == data,
                  try ProjectFiles.regularFingerprint(name, in: directory) == observed,
                  ProjectFiles.matchesDirectory(directory, named: "Workflows", in: rootFD) else {
                throw ProjectStoreError.externalModification
            }
        }, afterRename: { try checkpoint?(.manifestPublished) })
        // The committed pointer still has to pass every filesystem and digest check in
        // workflowState(). Cache only the pure archive validation that just succeeded,
        // and only after the manifest has durably published this exact encoding.
        validatedWorkflowRead = .init(pointer: pointer, history: history, diskBytes: data, bytes: full, assets: manifest.assets, archive: archive)
        trackWorkflowCommit(pointer, written: written, previous: previous, directory: directory)
    }

    public func publishWorkflowAsset(data: Data, mediaType: String, metadata: MediaMetadata = .init(),
                                      name: String, parents: [WorkflowAssetReference] = [], operationID: String,
                                      stepID: UUID? = nil, request: InferenceRequest? = nil,
                                      details: [String: String] = [:], assetID: UUID = UUID()) throws -> WorkflowPublishedAsset {
        try publishWorkflowAsset(data: data, mediaType: mediaType, metadata: metadata, name: name, parents: parents,
                                 operationID: operationID, stepID: stepID, request: request, details: details, assetID: assetID, checkpoint: nil)
    }

    func publishWorkflowAsset(data: Data, mediaType: String, metadata: MediaMetadata, name: String,
                              parents: [WorkflowAssetReference], operationID: String, stepID: UUID?,
                              request: InferenceRequest?, details: [String: String], assetID: UUID,
                              checkpoint: (@Sendable (WorkflowStoreCheckpoint) throws -> Void)?,
                              verifiedVideo: VideoAssetMetadata? = nil, copiedAudioOrigin: AudioOrigin? = nil,
                              externalLocation: AssetFileLocation? = nil,
                              copiesPinnedImage: Bool = false,
                              generatedPrompt: String? = nil,
                              stagedCollection: CollectionStaging? = nil) throws -> WorkflowPublishedAsset {
        try checkLocation()
        var metadata = metadata
        var archive = try editableWorkflow()
        let hash = Self.workflowHash(data)
        if let externalLocation {
            guard operationID == "d.asset.import", let source = externalLocation.url,
                  try AssetLocationFiles.read(source, maximum: data.count).data == data else { throw ProjectStoreError.externalModification }
        }
        let validationName = WorkflowMediaFormat.descriptor(mediaType).map { "content." + $0.suffix }
        // Only a newly imported external asset can have a transitory inspection
        // file. Never unlink the primary bytes of a publication or retry.
        let validationFolder: Int32? = externalLocation == nil || stagedCollection != nil ||
            manifest.assets.contains(where: { $0.id == assetID })
            ? nil : try? ProjectFiles.openRelativeDirectory("WorkflowAssets/\(assetID.uuidString)", in: rootFD)
        var validationIdentity: AssetFileFingerprint?
        if let folder = validationFolder, let name = validationName {
            var value = stat()
            if fstatat(folder, name, &value, AT_SYMLINK_NOFOLLOW) == 0,
               value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
               (try? ProjectFiles.read(relative: name, in: folder, limit: data.count)) == data { validationIdentity = .init(value) }
        }
        defer {
            if let folder = validationFolder {
                defer { Darwin.close(folder) }
                var current = stat()
                if let name = validationName, let identity = validationIdentity,
                   fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   AssetFileFingerprint(current) == identity { _ = unlinkat(folder, name, 0); _ = fsync(folder) }
            }
        }
        if let record = archive.assets.first(where: { $0.reference.assetID == assetID }),
           let asset = manifest.assets.first(where: { $0.id == assetID }) {
            guard record.reference.sha256 == hash, asset.mediaType == mediaType,
                  record.operationID == operationID, asset.role == (operationID == "d.asset.import" ? .original : .result) else { throw WorkflowIssue("资产身份重复且内容不符。", code: "project.failure.duplicateAssetIdentityContentMismatch") }
            _ = try workflowData(record.reference)
            return .init(record: record, asset: asset)
        }
        // Assign only on first publication, inside the store transaction. Retries
        // above return the original metadata even if the user has since renamed it.
        let name = generatedPrompt.map {
            GeneratedAssetName.title(prompt: $0, project: manifest.name, existing: manifest.assets)
        } ?? name
        guard !manifest.assets.contains(where: { $0.id == assetID }), !name.isEmpty,
              let format = WorkflowMediaFormat.descriptor(mediaType),
              data.count <= format.maximumBytes else { throw WorkflowIssue("发布内容类型、大小或身份不合法。", code: "project.failure.publishedContentInvalid") }
        if mediaType == "text/plain" || mediaType == "text/markdown" {
            guard data.count <= 1_048_576, String(data: data, encoding: .utf8) != nil else { throw WorkflowIssue("文字必须为不超过 1 MiB 的 UTF-8。", code: "project.failure.textEncodingOrSizeInvalid") }
        } else if mediaType == WorkflowTextResponseFile.mediaType {
            _ = try WorkflowTextResponseFile.decodeContent(data)
        } else if format.kind == .document {
            try DocumentTextExtractor.validateOriginal(data, mediaType: mediaType)
        } else if format.kind == .image, operationID == "d.asset.import" || copiesPinnedImage {
            // A pinned copy carries the exact verified source bytes, including large originals.
            let inspected: MediaMetadata
            do {
                inspected = try ImageReferencePixels.originalImageMetadata(data, mediaType: mediaType)
            } catch is ImageReferencePixelsError where operationID == "d.asset.import" && details["convertedFromImageFormat"] != nil {
                throw ImportedStillImage.unreadable
            }
            guard metadata.width == nil || metadata.width == inspected.width,
                  metadata.height == nil || metadata.height == inspected.height else {
                throw WorkflowIssue("图片内容与声明不符或无法完整解码。", code: "project.failure.imageDeclarationOrDecodeMismatch")
            }
            metadata.width = inspected.width
            metadata.height = inspected.height
            if operationID == "d.asset.import" {
                metadata.bitDepth = metadata.bitDepth ?? inspected.bitDepth
                metadata.colorSpace = metadata.colorSpace ?? inspected.colorSpace
            }
        } else if format.kind == .image {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            let generated = WorkflowModelRoutes.isImage(operationID) || request?.input.capability == .imageGeneration
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  CGImageSourceGetCount(source) == 1,
                  CGImageSourceGetStatus(source) == .statusComplete,
                  let type = CGImageSourceGetType(source),
                  WorkflowImageProcessor.mediaType(for: type as String) == mediaType,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
                  metadata.width == width, metadata.height == height,
                  (try? ImageReferencePixels.checkPixelCount(width: width, height: height)) != nil,
                  !generated || (width <= 8192 && height <= 8192 && width * height <= 32 * 1_024 * 1_024),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 256,
                      kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary),
                  let pixels = thumbnail.dataProvider?.data, CFDataGetLength(pixels) > 0,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw WorkflowIssue("图片内容与声明不符或无法完整解码。", code: "project.failure.imageDeclarationOrDecodeMismatch") }
        }
        if format.kind == .audio {
            let url = try stageWorkflowMedia(data, assetID: assetID, suffix: format.suffix, limit: format.maximumBytes,
                                             collection: stagedCollection)
            let original = operationID == "d.asset.import"
            let isACE = request.map { if case .audio(let audio) = $0.input { return audio.ace != nil }; return false } ?? false
            let inspection = try AudioMediaInspector.inspect(at: url, policy: original ? .workflowOriginal : (isACE ? .aceGenerated : .generated))
            guard inspection.contentSHA256 == hash,
                  ProjectFiles.audioMediaType(inspection.format.container) == mediaType else {
                throw WorkflowIssue("音频内容或容器与冻结输入不一致。", code: "project.failure.audioFrozenInputMismatch")
            }
            let origin: AudioOrigin
            if original { origin = .importedFile }
            else if let request, case .audio(let audio) = request.input {
                try ProjectFiles.validateCurrentAudioProfile(audio)
                guard inspection.format.container == .wav,
                      inspection.format.sampleRate == Double(audio.outputSampleRate),
                      inspection.format.channelCount == 2, inspection.format.floatingPoint,
                      inspection.format.bitDepth == 32,
                      inspection.format.frameCount == (try ProjectFiles.expectedWorkflowAudioFrames(audio, details: details)) else {
                    throw WorkflowIssue("音频产物不符合实际请求的采样率、声道或时长。", code: "project.failure.audioOutputSpecificationsMismatch")
                }
                origin = .modelGenerated
            } else { origin = .programGenerated }
            metadata = .init(audio: .init(format: inspection.format, contentSHA256: hash, origin: copiedAudioOrigin ?? origin))
        } else if format.kind == .video {
            guard let verifiedVideo, verifiedVideo.contentSHA256 == hash,
                  verifiedVideo.byteCount == data.count else { throw WorkflowIssue("视频必须先经过完整媒体检查。", code: "project.failure.videoMediaInspectionRequired") }
            metadata = .init(width: verifiedVideo.width, height: verifiedVideo.height, video: verifiedVideo)
        } else if [.notes, .chords, .tempo, .pitch].contains(format.kind) {
            let embeddedParents = try WorkflowMediaFormat.validateStructure(data, mediaType: mediaType)
            if mediaType == PitchAnalysisResult.mediaType {
                let result = try PitchResultFile.decode(data)
                guard let request, case .pitch(let pitch) = request.input else { throw WorkflowIssue("音高产物缺少冻结的识别请求。", code: "project.failure.pitchRecognitionRequestMissing") }
                try Self.validatePitchResult(result, request: pitch, runID: request.id)
                guard let parent = parents.first(where: { $0.kind == .audio && $0.assetID == result.source.assetID && $0.sha256 == result.source.contentSHA256 }),
                      let sourceAsset = manifest.assets.first(where: { $0.id == parent.assetID }) ??
                        stagedCollection?.assets.first(where: { $0.record.reference == parent })?.asset,
                      let audio = sourceAsset.metadata.audio,
                      audio.contentSHA256 == result.source.contentSHA256,
                      audio.format.sampleRate == result.source.sampleRate,
                      audio.format.frameCount == result.source.frameCount else { throw WorkflowIssue("音高来源不属于已发布的原声版本。", code: "project.failure.pitchSourceNotPublishedOriginal") }
                // Staged dependencies are verified together after the last suspension.
            }
            guard Set(embeddedParents).isSubset(of: Set(parents)) else { throw WorkflowIssue("结构数据来源必须保留在资产来源关系中。", code: "project.failure.structuredDataSourceRelationshipRequired") }
            metadata = .init()
        }
        for parent in parents where stagedCollection?.assets.contains(where: { $0.record.reference == parent }) != true {
            _ = try workflowData(parent)
        }
        let suffix = format.suffix
        let version = stagedCollection?.version(assetID: assetID, source: details["copiedFromVersion"], hash: hash) ?? UUID()
        let ref = WorkflowAssetReference(projectID: manifest.id, assetID: assetID, version: version,
                                         kind: format.kind, sha256: hash)
        var media = metadata
        if mediaType == "image/png" { media.imageContentSHA256 = hash }
        else { media.imageContentSHA256 = nil }
        let asset = ProjectAsset(id: assetID, relativePath: "WorkflowAssets/\(assetID.uuidString)/content.\(suffix)",
                                 mediaType: mediaType, role: operationID == "d.asset.import" ? .original : .result, metadata: media, name: name,
                                 fileLocations: externalLocation.map { .init(sha256: hash, byteCount: UInt64(data.count), preferredLocationID: $0.id, locations: [$0]) })
        let record = WorkflowAssetRecord(reference: ref, parents: parents, operationID: operationID,
                                          stepID: stepID, request: request, metadata: details)
        if externalLocation == nil {
            _ = try stageWorkflowMedia(data, assetID: assetID, suffix: suffix, limit: format.maximumBytes, collection: stagedCollection)
        }
        try checkpoint?(.assetDurable)
        if stagedCollection != nil { return .init(record: record, asset: asset) }
        archive.assets.append(record); archive.revision = UUID()
        try commitWorkflow(archive, assets: manifest.assets + [asset], checkpoint: checkpoint)
        return .init(record: record, asset: asset)
    }

    /// An existing unregistered file must match exactly. A collection tracks
    /// only files it creates exclusively, including audio and video inspection.
    private func stageWorkflowMedia(_ data: Data, assetID: UUID, suffix: String, limit: Int,
                                    collection: CollectionStaging? = nil) throws -> URL {
        try checkLocation()
        guard data.count <= limit else { throw WorkflowIssue("媒体超过此格式的读取预算。", code: "project.failure.mediaReadBudgetExceeded") }
        let folder = try ProjectFiles.openOrCreateDirectory("WorkflowAssets", in: rootFD)
        defer { Darwin.close(folder) }
        let directory = try ProjectFiles.openOrCreateDirectory(assetID.uuidString, in: folder)
        defer { Darwin.close(directory) }
        let filename = "content.\(suffix)"
        var info = stat()
        if fstatat(directory, filename, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard try ProjectFiles.read(relative: filename, in: directory, limit: limit) == data else {
                throw WorkflowIssue("已有未登记资产内容不同，保留原件并停止。", code: "project.failure.existingUnregisteredAssetContentMismatch")
            }
        } else {
            guard errno == ENOENT else { throw ProjectFiles.error() }
            var held: Int32 = -1
            defer { if held >= 0 { Darwin.close(held) } }
            try ProjectFiles.publish(in: directory, name: filename, replacing: false, afterRename: {
                // RENAME_EXCL succeeded. Record ownership even if directory sync now fails.
                guard let collection else { return }
                var created = stat()
                guard fstat(held, &created) == 0 else { throw ProjectFiles.error() }
                collection.files.append((assetID, filename, held, AssetFileFingerprint(created), Self.workflowHash(data)))
                held = -1
            }) { fd in
                try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                if isTemporaryChatStorage { ChatTemporaryStorage.markTemporaryFile(fd, in: directory, bytes: data) }
                if collection != nil {
                    held = fcntl(fd, F_DUPFD_CLOEXEC, 0)
                    guard held >= 0 else { throw ProjectFiles.error() }
                }
            }
        }
        return rootURL.appendingPathComponent("WorkflowAssets/\(assetID.uuidString)/" + filename)
    }

    /// The same full decoder verifies the generated media before the Store publishes it.
    /// `expected` is a validation expectation, never a claim that an imported file was generated here.
    public func publishWorkflowVideo(data: Data, expected: VideoRequest, name: String,
                                     parents: [WorkflowAssetReference] = [], operationID: String,
                                     stepID: UUID? = nil, request: InferenceRequest? = nil,
                                     details: [String: String] = [:], assetID: UUID = UUID(),
                                     generatedPrompt: String? = nil) async throws -> WorkflowPublishedAsset {
        let format = WorkflowMediaFormat.descriptor("video/mp4")!
        let url = try stageWorkflowMedia(data, assetID: assetID, suffix: format.suffix, limit: format.maximumBytes)
        let inspected = try await VideoMediaInspector.inspect(at: url, expected: expected)
        try checkLocation()
        guard inspected.contentSHA256 == Self.workflowHash(data) else { throw ProjectStoreError.externalModification }
        if let request {
            guard case .video(let actual) = request.input, actual == expected else { throw WorkflowIssue("视频请求与检查期望不一致。", code: "project.failure.videoRequestInspectionMismatch") }
        }
        return try publishWorkflowAsset(data: data, mediaType: "video/mp4", metadata: .init(), name: name,
            parents: parents, operationID: operationID, stepID: stepID, request: request, details: details,
            assetID: assetID, checkpoint: nil, verifiedVideo: inspected, generatedPrompt: generatedPrompt)
    }

    public func workflowData(_ ref: WorkflowAssetReference) throws -> Data {
        let asset = try workflowVersionAsset(ref)
        let data = try readAssetData(asset, limit: WorkflowMediaFormat.descriptor(asset.mediaType)!.maximumBytes)
        try verifyWorkflowDigest(data, reference: ref)
        return data
    }

    private func workflowVersionAsset(_ ref: WorkflowAssetReference) throws -> ProjectAsset {
        let archive = try editableWorkflow()
        guard ref.projectID == manifest.id, archive.assets.contains(where: { $0.reference == ref }),
              let asset = manifest.assets.first(where: { $0.id == ref.assetID }) else { throw WorkflowIssue("资产版本不属于当前项目。", code: "project.failure.assetVersionOutsideCurrentProject") }
        guard WorkflowMediaFormat.descriptor(asset.mediaType)?.kind == ref.kind else { throw WorkflowIssue("媒体类型不匹配。", code: "project.failure.mediaTypeMismatch") }
        return asset
    }

    private func verifyWorkflowDigest(_ data: Data, reference: WorkflowAssetReference) throws {
        guard Self.workflowHash(data) == reference.sha256 else {
            throw WorkflowIssue("原始资产已改变；停止执行，未重新绑定新内容。", code: "project.failure.originalAssetChanged")
        }
    }

    /// Browsing a legacy asset must not pin it, write a workflow generation or copy an input.
    public func readOnlyAsset(id: UUID, reference: WorkflowAssetReference? = nil) throws -> ProjectReadOnlyContent {
        try Task.checkCancellation()
        try checkLocation(); try verifyUnchangedManifest()
        let snapshot = try assetMetadataSnapshot(id: id, reference: reference)
        guard let format = WorkflowMediaFormat.descriptor(snapshot.asset.mediaType) else { throw WorkflowIssue("此素材格式尚不支持只读查看。", code: "project.failure.assetReadOnlyPreviewUnsupported") }
        let bytes = try readAssetData(snapshot.asset, limit: format.maximumBytes, cancellable: true)
        try Task.checkCancellation()
        let digest = Self.workflowHash(bytes)
        let expected = reference?.sha256 ?? snapshot.record?.reference.sha256 ?? snapshot.asset.metadata.imageContentSHA256
            ?? snapshot.asset.metadata.audio?.contentSHA256 ?? snapshot.asset.metadata.video?.contentSHA256 ?? snapshot.asset.metadata.pitch?.contentSHA256
        guard expected == nil || expected == digest else { throw WorkflowIssue("素材内容与固定版本不符；未登记或替换内容。", code: "project.failure.assetFixedVersionMismatch") }
        try Task.checkCancellation()
        return .init(token: .init(snapshot: snapshot, sha256: digest, kind: format.kind), metadata: snapshot, data: bytes)
    }

    public func readOnlyAsset(_ token: ProjectReadOnlyAsset) throws -> ProjectReadOnlyContent {
        guard token.projectID == manifest.id, token.instanceID == manifest.effectiveInstanceID else { throw WorkflowIssue("只读素材所属实例已改变。", code: "project.failure.readOnlyAssetInstanceChanged") }
        let result = try readOnlyAsset(id: token.assetID, reference: token.registeredReference)
        guard result.token == token else { throw WorkflowIssue("只读素材版本已改变；没有改用最新文件。", code: "project.failure.readOnlyAssetVersionChanged") }
        return result
    }

    public func readOnlyAudioPolicy(_ token: ProjectReadOnlyAsset) throws -> AudioInspectionPolicy {
        let content = try readOnlyAsset(token)
        guard token.kind == .audio else { throw WorkflowIssue("不是音频素材。", code: "project.failure.audioAssetRequired") }
        return try audioInspectionPolicy(for: content.metadata.asset)
    }

    /// A regular independent file, atomically published without replacing another file.
    public func exportReadOnlyCopy(_ token: ProjectReadOnlyAsset, to destination: URL) throws {
        let content = try readOnlyAsset(token)
        let bytes = try content.ordinaryData(requireComplete: false)
        guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.lastPathComponent.isEmpty else {
            throw ProjectStoreError.unsafePath(destination.path)
        }
        let parent = try ProjectFiles.openDirectory(destination.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try ProjectFiles.publishExport(to: destination, parent: parent, checkpoint: nil) { fd in
            try bytes.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
        }
    }

    public func workflowText(_ reference: WorkflowAssetReference) throws -> String {
        guard reference.kind == .text else { throw WorkflowIssue("需要文字资产。", code: "project.failure.textAssetRequired") }
        let bytes = try workflowData(reference)
        if manifest.assets.first(where: { $0.id == reference.assetID })?.mediaType == WorkflowTextResponseFile.mediaType {
            return try WorkflowTextResponseFile.decodeContent(bytes).rawText
        }
        guard let text = String(data: bytes, encoding: .utf8) else { throw WorkflowIssue("文字不是完整 UTF-8。", code: "project.failure.textUTF8Incomplete") }
        return text
    }

    func workflowTextResponse(_ reference: WorkflowAssetReference) throws -> TextResponse? {
        let bytes = try workflowData(reference)
        guard manifest.assets.first(where: { $0.id == reference.assetID })?.mediaType == WorkflowTextResponseFile.mediaType else { return nil }
        return try WorkflowTextResponseFile.decodeContent(bytes).response
    }

    public func workflowLanguageContent(_ reference: WorkflowAssetReference) throws -> WorkflowLanguageContent {
        let bytes = try workflowData(reference)
        if manifest.assets.first(where: { $0.id == reference.assetID })?.mediaType == WorkflowTextResponseFile.mediaType {
            return try WorkflowTextResponseFile.decodeContent(bytes)
        }
        return .init(rawText: try workflowText(reference))
    }

    public func workflowMedia(_ reference: WorkflowAssetReference) throws -> (URL, ProjectAsset) {
        _ = try workflowData(reference)
        guard let asset = manifest.assets.first(where: { $0.id == reference.assetID }) else { throw ProjectStoreError.missingAsset }
        return (try assetURL(for: asset), asset)
    }

    /// Playback uses the admitted asset and recipe, never a caller's free-form profile label.
    public func workflowAudioPlaybackPolicy(_ reference: WorkflowAssetReference) throws -> AudioInspectionPolicy {
        _ = try workflowData(reference)
        guard reference.kind == .audio,
              let asset = manifest.assets.first(where: { $0.id == reference.assetID }) else {
            throw ProjectStoreError.missingAsset
        }
        return try audioInspectionPolicy(for: asset)
    }

    /// Pin an existing project asset, without copying it into a second asset system.
    public func pinWorkflowAsset(_ id: UUID, expected: ProjectReadOnlyAsset? = nil) throws -> WorkflowAssetReference {
        if let expected {
            guard expected.projectID == manifest.id, expected.instanceID == manifest.effectiveInstanceID,
                  expected.assetID == id, let asset = manifest.assets.first(where: { $0.id == id }),
                  asset.mediaType == expected.mediaType, asset.relativePath == expected.relativePath,
                  WorkflowMediaFormat.descriptor(asset.mediaType)?.kind == expected.kind else { throw WorkflowIssue("Dragged original identity changed.", code: "project.failure.draggedOriginalIdentityChanged") }
        }
        var archive = try editableWorkflow()
        var active = Set<UUID>()
        func pin(_ assetID: UUID) throws -> WorkflowAssetReference {
            guard active.count < 128, !active.contains(assetID) else { throw WorkflowIssue("既有素材的来源循环或过深。", code: "project.failure.existingAssetSourceCycleOrDepthExceeded") }
            if let record = archive.assets.first(where: { $0.reference.assetID == assetID }) {
                if let asset = manifest.assets.first(where: { $0.id == assetID }) {
                    guard let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw WorkflowIssue("素材格式不支持。", code: "project.failure.assetFormatUnsupported") }
                    let bytes = try readAssetData(asset, limit: format.maximumBytes)
                    guard (assetID != id || expected == nil || (expected?.sha256 == Self.workflowHash(bytes) && (expected?.registeredReference == nil || expected?.registeredReference == record.reference))), Self.workflowHash(bytes) == record.reference.sha256 else { throw WorkflowIssue("已发布素材改变，拒绝重新绑定。", code: "project.failure.publishedAssetChangedRebindingRefused") }
                } else { throw WorkflowIssue("素材不存在。", code: "project.failure.assetMissing") }
                return record.reference
            }
            guard let asset = manifest.assets.first(where: { $0.id == assetID }),
                  let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw WorkflowIssue("此素材不属于当前已适配的格式。", code: "project.failure.assetFormatNotAdapted") }
            let data = try readAssetData(asset, limit: format.maximumBytes)
            let digest = Self.workflowHash(data)
            guard assetID != id || expected == nil || (expected?.sha256 == digest && expected?.registeredReference == nil) else { throw WorkflowIssue("Dragged original bytes changed before registration.", code: "project.failure.draggedOriginalBytesChangedBeforeRegistration") }
            if let expected = asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256, expected != digest {
                throw WorkflowIssue("已登记原件的摘要改变；未将新内容冒充原件。", code: "project.failure.registeredOriginalDigestChanged")
            }
            let ref = WorkflowAssetReference(projectID: manifest.id, assetID: assetID,
                kind: format.kind, sha256: digest)
            let job = manifest.jobs.first { $0.id == asset.jobID }
            active.insert(assetID)
            var parents = try job?.imageReferenceAssetID.map { [try pin($0)] } ?? []
            if let sourceID = asset.metadata.pitch?.source.assetID { parents.append(try pin(sourceID)) }
            active.remove(assetID)
            archive.assets.append(.init(reference: ref, parents: parents, operationID: "d.asset.existing", request: job?.request,
                metadata: ["source": "existing-project-asset", "priorDigest": asset.metadata.imageContentSHA256 == nil ? "unknown" : "verified"]))
            return ref
        }
        let ref = try pin(id)
        archive.revision = UUID(); try commitWorkflow(archive, assets: manifest.assets)
        return ref
    }

    /// Probe oversized inputs before a misleading audio/video suffix can grant
    /// a larger read budget. The prefix can only reject, never admit a file.
    private func importWorkflowRead(_ source: URL, maximum: Int) throws -> AssetLocationFiles.Read {
        try Task.checkCancellation()
        let parent = try ProjectFiles.openDirectory(source.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let fd = try ProjectFiles.openRelativeFile(source.lastPathComponent, in: parent)
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ProjectFiles.error() }
        if info.st_size > ImageReferencePixels.maximumInputBytes {
            var header = [UInt8](repeating: 0, count: ImportedStillImage.probeBytes)
            var count: Int
            repeat { count = Darwin.read(fd, &header, header.count) } while count < 0 && errno == EINTR
            guard count >= 0 else { throw ProjectFiles.error() }
            if ImportedStillImage.isImage(Data(header.prefix(count))) || ImportedStillImage.hasImageExtension(source) {
                throw ImportedStillImage.byteLimit
            }
        }
        let frozen = try AssetLocationFiles.read(source, maximum: maximum)
        guard frozen.fingerprint == AssetFileFingerprint(info) else { throw ProjectStoreError.externalModification }
        return frozen
    }

    /// Keep the full MP4 decoder, but route images from the same immutable
    /// snapshot before video staging or external bookmark registration.
    public func importWorkflowMediaFile(at source: URL, mode: AssetImportMode = .copy) async throws -> WorkflowPublishedAsset {
        guard source.pathExtension.lowercased() == "mp4" else { return try importWorkflowFile(at: source, mode: mode) }
        try checkLocation()
        let format = WorkflowMediaFormat.descriptor("video/mp4")!
        let frozen = try importWorkflowRead(source, maximum: format.maximumBytes)
        let data = frozen.data
        if ImportedStillImage.isImage(data) {
            return try importWorkflowImage(frozen, at: source, mode: mode)
        }
        let placement = mode == .reference ? try AssetLocationFiles.register(source, read: frozen, role: .externalOriginal) : nil
        let id = UUID(), url = try stageWorkflowMedia(data, assetID: id, suffix: format.suffix, limit: format.maximumBytes)
        let metadata = try await VideoMediaInspector.inspectImported(at: url)
        try checkLocation()
        guard metadata.contentSHA256 == Self.workflowHash(data) else { throw ProjectStoreError.externalModification }
        return try publishWorkflowAsset(data: data, mediaType: "video/mp4", metadata: .init(), name: source.lastPathComponent,
            parents: [], operationID: "d.asset.import", stepID: nil, request: nil, details: ["origin": "explicit-file-snapshot"],
            assetID: id, checkpoint: nil, verifiedVideo: metadata, externalLocation: placement)
    }

    /// Historical name. Route clipboard and promised bytes by content.
    public func importWorkflowPNG(_ data: Data, name: String) throws -> WorkflowPublishedAsset {
        try checkLocation()
        let image = try ImportedStillImage.prepare(data)
        try Task.checkCancellation()
        var details = image.details
        details["origin"] = "explicit-clipboard-snapshot"
        return try publishWorkflowAsset(data: image.data, mediaType: image.mediaType, metadata: image.metadata,
            name: name, operationID: "d.asset.import", details: details)
    }

    private func importWorkflowImage(_ frozen: AssetLocationFiles.Read, at source: URL,
                                     mode: AssetImportMode) throws -> WorkflowPublishedAsset {
        let image = try ImportedStillImage.prepare(frozen.data)
        try Task.checkCancellation()
        let placement: AssetFileLocation?
        if mode == .reference, image.data == frozen.data {
            placement = try AssetLocationFiles.register(source, read: frozen, role: .externalOriginal)
        } else {
            placement = nil
        }
        var details = image.details
        details["origin"] = placement == nil ? "explicit-file-snapshot" : "explicit-file-reference"
        details["sourceName"] = source.lastPathComponent
        return try publishWorkflowAsset(data: image.data, mediaType: image.mediaType, metadata: image.metadata,
            name: source.lastPathComponent, parents: [], operationID: "d.asset.import", stepID: nil, request: nil,
            details: details, assetID: UUID(), checkpoint: nil, externalLocation: placement)
    }

    /// Import snapshots approved files. Subsequent source changes do not change the published version.
    /// Keep audio and music sidecars out of chat. Image admission uses the same
    /// frozen bytes as publication so changing a suffix cannot bypass the check.
    public func importChatAttachment(at source: URL) async throws -> WorkflowPublishedAsset {
        guard source.isFileURL else { throw WorkflowIssue("chat.fileOnly", code: "chat.fileOnly") }
        if source.pathExtension.lowercased() == "mp4" {
            return try await importWorkflowMediaFile(at: source)
        }
        return try importWorkflowFile(at: source, mode: .copy, chat: true)
    }

    public func importWorkflowFile(at source: URL, mode: AssetImportMode = .copy) throws -> WorkflowPublishedAsset {
        try importWorkflowFile(at: source, mode: mode, chat: false)
    }

    private func importWorkflowFile(at source: URL, mode: AssetImportMode, chat: Bool) throws -> WorkflowPublishedAsset {
        try checkLocation()
        let audioImport = ["wav", "caf"].contains(source.pathExtension.lowercased())
        let readLimit = audioImport && !chat ? AudioInspectionPolicy.workflowOriginal.maximumBytes : ImageReferencePixels.maximumInputBytes
        let frozen = try importWorkflowRead(source, maximum: readLimit)
        let data = frozen.data
        if ImportedStillImage.isImage(data) {
            return try importWorkflowImage(frozen, at: source, mode: mode)
        }
        if ImportedStillImage.hasImageExtension(source) { throw ImportedStillImage.unreadable }
        if chat, !["pdf", "docx"].contains(source.pathExtension.lowercased()),
           !DocumentTextExtractor.supportsPlainText(fileExtension: source.pathExtension) {
            throw WorkflowIssue("chat.supportedDocuments", code: "chat.supportedDocuments")
        }
        let placement = mode == .reference ? try AssetLocationFiles.register(source, read: frozen, role: .externalOriginal) : nil
        func publish(_ mediaType: String) throws -> WorkflowPublishedAsset {
            try publishWorkflowAsset(data: data, mediaType: mediaType, metadata: .init(), name: source.lastPathComponent,
                parents: [], operationID: "d.asset.import", stepID: nil, request: nil,
                details: ["origin": mode == .reference ? "explicit-file-reference" : "explicit-file-snapshot", "sourceName": source.lastPathComponent],
                assetID: UUID(), checkpoint: nil, externalLocation: placement)
        }
        if audioImport { return try publish(source.pathExtension.lowercased() == "wav" ? "audio/wav" : "audio/x-caf") }
        if source.pathExtension.lowercased() == "pdf" { return try publish("application/pdf") }
        if source.pathExtension.lowercased() == "docx" { return try publish(DocumentTextExtractor.docxMediaType) }
        if source.lastPathComponent.hasSuffix(".notes.json") || source.lastPathComponent.hasSuffix(".chords.json") || source.lastPathComponent.hasSuffix(".tempo.json") {
            let type = source.lastPathComponent.hasSuffix(".notes.json") ? WorkflowMediaFormat.noteType :
                (source.lastPathComponent.hasSuffix(".chords.json") ? WorkflowMediaFormat.chordType : WorkflowMediaFormat.tempoType)
            return try publish(type)
        }
        if DocumentTextExtractor.supportsPlainText(fileExtension: source.pathExtension) {
            _ = try DocumentTextExtractor.validatePlainText(data)
            return try publish("text/plain")
        }
        throw WorkflowIssue("请选择当前支持的UTF-8文字/代码/CSV、PDF、DOCX、PNG、JPEG、PCM WAV/CAF或音乐结构文件。", code: "project.failure.supportedAssetFileRequired")
    }
}

extension ProjectStore {
    public func readWorkflowBackendImage(_ artifact: ArtifactReference, runID: UUID) throws -> Data {
        try checkLocation()
        // Same backend-owned output convention used by ProjectJob. Never follow an arbitrary backend URL.
        guard artifact.mediaType == "image/png" else { throw WorkflowIssue("后端媒体类型无效。", code: "project.failure.backendMediaTypeInvalid") }
        let relative = try ProjectFiles.relativeArtifact(artifact.url, root: rootURL, jobID: runID)
        return try ProjectFiles.read(relative: relative, in: rootFD, limit: 64 * 1_024 * 1_024)
    }

    public func readWorkflowBackendMedia(_ artifact: ArtifactReference, request: InferenceRequest) throws -> Data {
        try checkLocation()
        let relative: String, limit: Int
        switch request.input {
        case .audio:
            guard artifact.mediaType == "audio/wav" else { throw WorkflowIssue("音频后端输出格式不符。", code: "project.failure.audioBackendOutputFormatMismatch") }
            relative = try ProjectFiles.relativeAudioArtifact(artifact.url, root: rootURL, jobID: request.id)
            limit = AudioLimits.maximumGeneratedBytes
        case .video:
            guard artifact.mediaType == "video/mp4" else { throw WorkflowIssue("视频后端输出格式不符。", code: "project.failure.videoBackendOutputFormatMismatch") }
            relative = try ProjectFiles.relativeVideoArtifact(artifact.url, root: rootURL, jobID: request.id)
            limit = WorkflowMediaFormat.descriptor("video/mp4")!.maximumBytes
        case .pitch(let pitch):
            guard artifact.mediaType == PitchAnalysisResult.mediaType,
                  artifact.url.standardizedFileURL == rootURL.appendingPathComponent("Tasks/\(request.id.uuidString)/pitch.json").standardizedFileURL else {
                throw WorkflowIssue("音高后端输出位置不符。", code: "project.failure.pitchBackendOutputLocationMismatch")
            }
            relative = "Tasks/\(request.id.uuidString)/pitch.json"; limit = PitchAnalysisResult.maximumJSONBytes
            let data = try ProjectFiles.read(relative: relative, in: rootFD, limit: limit)
            try Self.validatePitchResult(PitchResultFile.decode(data), request: pitch, runID: request.id)
            return data
        default: throw WorkflowIssue("此入口只读取音频、视频或音高的任务输出。", code: "project.failure.taskOutputMediaTypeUnsupported")
        }
        return try ProjectFiles.read(relative: relative, in: rootFD, limit: limit)
    }

    /// A directory package atomically publishes media, a portable recipe and a receipt as one unit.
    /// Export never includes model paths, bookmarks, account information, or the private inference request.
    public func exportWorkflowAssets(_ refs: [WorkflowAssetReference], name: String, exportID: UUID,
                                      directory: URL, verifyOnly: Bool = false, expectedDirectory: String? = nil) throws -> WorkflowExportReceipt {
        let archive = try editableWorkflow()
        guard !refs.isEmpty, refs.count <= 8, !name.isEmpty, name.utf8.count <= 128,
              !name.contains("/"), !name.contains("\\"), !name.contains(".."), !name.contains("\0") else {
            throw WorkflowIssue("导出名称必须是单个安全文件名。", code: "project.failure.exportFilenameInvalid")
        }
        struct Recipe: Codable {
            struct Item: Codable {
                let reference: WorkflowAssetReference; let filename: String?; let parents: [WorkflowAssetReference]
                let operationID: String; let stepID: UUID?; let modelRevision: String?; let input: InferenceInput?
                let mediaType: String; let metadata: MediaMetadata
                let seedDecimal: String?; let processing: [String: String]
            }
            let version: Int; let exportID: UUID; let items: [Item]; let provenance: [Item]; let promptDisclosure: String
        }
        func item(_ ref: WorkflowAssetReference, filename: String?) throws -> Recipe.Item {
            guard let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
                  let record = archive.assets.first(where: { $0.reference == ref }) else { throw WorkflowIssue("来源资产缺失。", code: "project.failure.sourceAssetMissing") }
            // Reference-image requests contain a private normalized-pixel URL; portable recipe retains only source IDs.
            let input: InferenceInput?
            var seed: String?
            if let request = record.request, case .image(let image) = request.input {
                input = .image(ImageRequest(prompt: "[withheld]", width: image.width, height: image.height,
                    steps: image.steps, guidanceScale: image.guidanceScale, seed: image.seed, executionProfile: image.executionProfile, loadingStrategy: image.loadingStrategy))
                seed = String(image.seed)
            } else if let request = record.request, case .text(let text) = request.input {
                input = .text(TextRequest(prompt: "[withheld]", maxTokens: text.maxTokens,
                    temperature: text.temperature, topP: text.topP, execution: text.execution,
                    loadingStrategy: text.loadingStrategy))
            }
            else { input = nil }
            let permitted: Set<String> = ["scalePolicy", "scale", "backgroundPolicy", "quality", "alpha",
                "originalFormat", "originalOrientation", "originalColorSpace", "normalizedOrientation", "normalizedColorSpace",
                "outputEncoding", "processor", "colorConversion", "encoding", "operation"]
            return .init(reference: ref, filename: filename, parents: record.parents, operationID: record.operationID,
                stepID: record.stepID, modelRevision: record.request?.model.revision, input: input,
                mediaType: filename != nil && (asset.mediaType == WorkflowTextResponseFile.mediaType || record.metadata["textResponse.v1"] != nil)
                    ? "text/plain" : asset.mediaType, metadata: asset.metadata, seedDecimal: seed,
                processing: record.metadata.filter { permitted.contains($0.key) })
        }
        var files: [(String, Data)] = []; var recipeItems: [Recipe.Item] = []; var provenance: [Recipe.Item] = []
        var visited = Set<WorkflowAssetReference>(), active = Set<WorkflowAssetReference>()
        func collect(_ ref: WorkflowAssetReference, depth: Int) throws {
            guard depth <= 128, visited.count < 4096, !active.contains(ref) else { throw WorkflowIssue("来源链循环或超出导出预算。", code: "project.failure.sourceChainCycleOrExportBudgetExceeded") }
            if visited.contains(ref) { return }
            active.insert(ref)
            let record = try item(ref, filename: nil)
            for parent in record.parents.sorted(by: { $0.assetID.uuidString < $1.assetID.uuidString }) { try collect(parent, depth: depth + 1) }
            active.remove(ref); visited.insert(ref); provenance.append(record)
        }
        for (i, ref) in refs.enumerated() {
            let data = try workflowData(ref)
            let record = try item(ref, filename: nil)
            if ref.kind == .text, record.mediaType == WorkflowTextResponseFile.mediaType ||
                archive.assets.first(where: { $0.reference == ref })?.metadata["textResponse.v1"] != nil {
                let content = try readOnlyAsset(id: ref.assetID, reference: ref)
                let file = "\(i + 1).txt"
                files.append((file, try content.ordinaryData(requireComplete: true)))
                recipeItems.append(try item(ref, filename: file))
                try collect(ref, depth: 0)
                continue
            }
            guard let ext = WorkflowMediaFormat.descriptor(record.mediaType)?.suffix else { throw WorkflowIssue("导出资产类型无效。", code: "project.failure.exportAssetTypeInvalid") }
            let file = "\(i + 1).\(ext)"; files.append((file, data)); recipeItems.append(try item(ref, filename: file))
            try collect(ref, depth: 0)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let recipe = try encoder.encode(Recipe(version: 1, exportID: exportID, items: recipeItems,
            provenance: provenance, promptDisclosure: "withheld; full requests remain in the private project"))
        files.append(("recipe.json", recipe))
        return try publishWorkflowExport(files: files, name: name, exportID: exportID, directory: directory, verifyOnly: verifyOnly, expectedDirectory: expectedDirectory)
    }

    /// A reading export, not an executable asset or a replacement for the private conversation tree.
    public func exportChatHTML(_ session: ChatSession, leafID: UUID, labels: ChatInterchange.ExportLabels = .english, exportID: UUID,
                               directory: URL, name: String = "chat-html") throws -> WorkflowExportReceipt {
        try checkLocation()
        let text = try ChatInterchange.exportHTML(session: session, leafID: leafID, labels: labels)
        return try publishWorkflowExport(files: [("conversation.html", Data(text.utf8))],
            name: name, exportID: exportID, directory: directory)
    }

    /// Presets are settings data, not generated artwork. Reuse the scoped atomic publisher.
    public func exportChatPresets(_ presets: [ChatPromptPreset], exportID: UUID,
                                  directory: URL, name: String = "chat-presets") throws -> WorkflowExportReceipt {
        try checkLocation()
        let bytes = try ChatPresetFile.encode(presets)
        return try publishWorkflowExport(files: [("presets.json", bytes)], name: name,
                                         exportID: exportID, directory: directory)
    }

    /// Explicit value export uses the same non-overwriting atomic package publication as media.
    public func exportWorkflowDatum(_ value: WorkflowDatum, format: String, name: String, exportID: UUID, directory: URL, verifyOnly: Bool = false, expectedDirectory: String? = nil) throws -> WorkflowExportReceipt {
        try checkLocation(); try value.validate()
        guard ["auto", "json", "midi"].contains(format) else { throw WorkflowIssue("导出格式不支持。", code: "project.failure.exportFormatUnsupported") }
        for reference in value.assetReferences { _ = try workflowData(reference) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let bytes: Data, suffix: String
        if format == "midi" {
            bytes = try WorkflowMusicPrograms.midi(sequence: WorkflowNoteSequence(datum: value)); suffix = "mid"
        } else if format == "auto", case .text(let text) = value { bytes = Data(text.utf8); suffix = "txt" }
        else { try WorkflowValueExportBudget.validate(value); bytes = try encoder.encode(value); suffix = "json" }
        guard bytes.count <= 16 * 1_024 * 1_024 else { throw WorkflowIssue("结构化导出超过16 MiB预算。", code: "project.failure.structuredExportSizeLimit") }
        struct ValueRecipe: Codable { let format: String; let version: Int; let exportID: UUID; let parents: [WorkflowAssetReference]; let encoding: String }
        let recipe = try encoder.encode(ValueRecipe(format: "d.workflow.value-export", version: 1, exportID: exportID,
            parents: value.assetReferences, encoding: suffix == "json" ? "D typed datum v1; preserves units and schema" : suffix))
        return try publishWorkflowExport(files: [("1." + suffix, bytes), ("recipe.json", recipe)], name: name, exportID: exportID, directory: directory, verifyOnly: verifyOnly, expectedDirectory: expectedDirectory)
    }

    private func publishWorkflowExport(files: [(String, Data)], name: String, exportID: UUID, directory: URL, verifyOnly: Bool = false, expectedDirectory: String? = nil) throws -> WorkflowExportReceipt {
        guard !name.isEmpty, name.utf8.count <= 128, !name.contains("/"), !name.contains("\\"), !name.contains(".."), !name.contains("\0"),
              !files.isEmpty, files.count <= 10, Set(files.map(\.0)).count == files.count,
              files.allSatisfy({ !$0.0.isEmpty && !$0.0.contains("/") && !$0.0.contains("\\") && !$0.0.contains("..") && !$0.0.contains("\0") && $0.0 != "receipt.json" }) else { throw WorkflowIssue("导出名称或内容清单无效。", code: "project.failure.exportNameOrManifestInvalid") }
        let parent = try ProjectFiles.openDirectory(directory); defer { Darwin.close(parent) }
        if let expectedDirectory, try WorkflowDirectoryIdentity.read(directory, descriptor: parent) != expectedDirectory {
            throw ProjectStoreError.externalModification
        }
        let packageName = name + "-" + exportID.uuidString + ".dexport"
        let destination = directory.appendingPathComponent(packageName, isDirectory: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let receipt = WorkflowExportReceipt(id: exportID, names: files.map(\.0), hashes: files.map { Self.workflowHash($0.1) })
        let receiptData = try encoder.encode(receipt)
        var info = stat()
        if fstatat(parent, packageName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw ProjectStoreError.alreadyExists(packageName) }
            let existing = try ProjectFiles.openRelativeDirectory(packageName, in: parent); defer { Darwin.close(existing) }
            var marker = stat()
            if fstatat(existing, "receipt.json", &marker, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                throw ProjectStoreError.alreadyExists(packageName)
            }
            let saved = try JSONDecoder().decode(WorkflowExportReceipt.self,
                from: ProjectFiles.read(relative: "receipt.json", in: existing, limit: 1_048_576))
            guard saved.id == receipt.id, saved.names == receipt.names, saved.hashes == receipt.hashes else {
                throw ProjectStoreError.alreadyExists(packageName)
            }
            for (filename, data) in files {
                guard try ProjectFiles.read(relative: filename, in: existing, limit: data.count) == data else {
                    throw WorkflowIssue("同名导出包内容改变，未覆盖。", code: "project.failure.existingExportPackageChanged")
                }
            }
            guard fsync(parent) == 0 else {
                throw WorkflowIssue("Export parent sync failed.", code: "project.failure.exportPublishedDirectorySyncFailed")
            }
            let current = try ProjectFiles.openDirectory(directory)
            defer { Darwin.close(current) }
            let confirmed = try ProjectFiles.openRelativeDirectory(packageName, in: current)
            defer { Darwin.close(confirmed) }
            for (held, reopened) in [(parent, current), (existing, confirmed)] {
                var lhs = stat(), rhs = stat()
                guard fstat(held, &lhs) == 0, fstat(reopened, &rhs) == 0,
                      lhs.st_dev == rhs.st_dev, lhs.st_ino == rhs.st_ino else { throw ProjectStoreError.externalModification }
            }
            return saved
        }
        guard errno == ENOENT else { throw ProjectFiles.error() }
        guard !verifyOnly else {
            throw WorkflowIssue("Select the original export folder.", code: "workflow.issue.verifyExportDestination")
        }
        let temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destination, create: true).resolvingSymlinksInPath()
        let staging = try ProjectFiles.openDirectory(temporary); defer { Darwin.close(staging) }
        var stagingInfo = stat(), targetInfo = stat()
        guard fstat(staging, &stagingInfo) == 0, fstat(parent, &targetInfo) == 0,
              stagingInfo.st_dev == targetInfo.st_dev else { throw WorkflowIssue("导出暂存位置不在目标卷；未发布。", code: "project.failure.exportStagingVolumeMismatch") }
        let content = try ProjectFiles.openOrCreateDirectory("content", in: staging); defer { Darwin.close(content) }
        for (filename, data) in files + [("receipt.json", receiptData)] {
            try ProjectFiles.publish(in: content, name: filename, replacing: false) { fd in
                try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
            }
            guard try ProjectFiles.read(relative: filename, in: content, limit: data.count) == data else { throw WorkflowIssue("导出回读不一致，未发布。", code: "project.failure.exportReadbackMismatch") }
        }
        guard fsync(content) == 0 else { throw ProjectFiles.error() }
        try Task.checkCancellation()
        let current = try ProjectFiles.openDirectory(directory)
        defer { Darwin.close(current) }
        var before = stat(), now = stat()
        guard fstat(parent, &before) == 0, fstat(current, &now) == 0,
              before.st_dev == now.st_dev, before.st_ino == now.st_ino else {
            throw ProjectStoreError.externalModification
        }
        guard renameatx_np(staging, "content", parent, packageName, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ProjectStoreError.alreadyExists(packageName) }
            throw ProjectFiles.error()
        }
        guard fsync(parent) == 0 else { throw WorkflowIssue("导出包已发布，但目录同步失败；请保留并检查，重试不会覆盖。", code: "project.failure.exportPublishedDirectorySyncFailed") }
        // Remove only our now-empty OS-created staging directory. A failed partial package is deliberately retained.
        if let owner = try? ProjectFiles.openDirectory(temporary.deletingLastPathComponent()) {
            _ = unlinkat(owner, temporary.lastPathComponent, AT_REMOVEDIR); Darwin.close(owner)
        }
        return receipt
    }
}

extension ProjectStore {
    /// App-supplied owner plus existing request/path validators grant access, never an arbitrary URL.
    public func copyRuntimeResult(_ result: InferenceResult, request: InferenceRequest,
                                  from owner: ProjectStore) async throws -> InferenceResult {
        guard owner !== self else { return result }
        let payloads = try await owner.runtimePayloads(result, request: request)
        try checkLocation()
        guard let job = manifest.jobs.first(where: { $0.id == request.id }), job.request == request,
              (!job.state.isTerminal || (job.state == .interrupted && job.artifactIDs.isEmpty)) else { throw ProjectStoreError.invalidTransition }
        for payload in payloads {
            let parts = try ProjectFiles.components(payload.path)
            var directory = dup(rootFD)
            guard directory >= 0 else { throw ProjectFiles.error() }
            defer { Darwin.close(directory) }
            for component in parts.dropLast() {
                let next = try ProjectFiles.openOrCreateDirectory(component, in: directory)
                Darwin.close(directory); directory = next
            }
            let name = parts.last!
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard try ProjectFiles.read(relative: name, in: directory, limit: payload.data.count) == payload.data else {
                    throw ProjectStoreError.externalModification
                }
                guard fsync(directory) == 0 else { throw ProjectFiles.error() }
            } else {
                guard errno == ENOENT else { throw ProjectFiles.error() }
                try ProjectFiles.publish(in: directory, name: name, replacing: false) { fd in
                    try payload.data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                }
            }
        }
        var metadata = result.metadata
        for payload in payloads { if let key = payload.metadataKey { metadata[key] = rootURL.appendingPathComponent(payload.path).path } }
        return .init(artifacts: payloads.compactMap { payload in
            payload.mediaType.map { ArtifactReference(url: rootURL.appendingPathComponent(payload.path), mediaType: $0) }
        }, metadata: metadata)
    }
    /// Reuse the destination's durable frozen requests; never claim a recovered file proves a completed run.
    public func recoverSharedRuntimeArtifacts(from owner: ProjectStore, names: ProjectCreationNames? = nil) async throws -> ProjectManifest {
        guard owner !== self else { return try await recoverPublishedArtifacts(names: names) }
        let requests = manifest.jobs.filter { $0.state == .interrupted && $0.artifactIDs.isEmpty }.map(\.request)
        for request in requests {
            for result in try await owner.unregisteredRuntimeResults(for: request) {
                _ = try await copyRuntimeResult(result, request: request, from: owner)
            }
        }
        return try await recoverPublishedArtifacts(names: names)
    }
    private func unregisteredRuntimeResults(for request: InferenceRequest) throws -> [InferenceResult] {
        try checkLocation()
        let suffix: String, type: String
        switch request.input {
        case .image: suffix = "image.png"; type = "image/png"
        case .audio: suffix = "job/output.wav"; type = "audio/wav"
        case .video: suffix = "output.mp4"; type = "video/mp4"
        default: return []
        }
        let tasks = try ProjectFiles.openRelativeDirectory("Tasks", in: rootFD); defer { Darwin.close(tasks) }
        var results: [InferenceResult] = []
        for name in try ProjectFiles.directoryNames(tasks) where ProjectFiles.taskOwner(name) == request.id {
            let artifact = ArtifactReference(url: rootURL.appendingPathComponent("Tasks/" + name + "/" + suffix), mediaType: type)
            // Only an owned final leaf counts; interrupted partial files remain untouched.
            guard FileManager.default.fileExists(atPath: artifact.url.path) else { continue }
            let result = InferenceResult(artifacts: [artifact])
            _ = try runtimePayloads(result, request: request)
            results.append(result)
        }
        return results
    }
    private struct RuntimePayload: Sendable {
        let path: String; let data: Data; let mediaType: String?; let metadataKey: String?
    }
    private func runtimePayloads(_ result: InferenceResult, request: InferenceRequest) throws -> [RuntimePayload] {
        try checkLocation()
        var payloads: [RuntimePayload] = []
        for artifact in result.artifacts {
            let data: Data
            if case .image = request.input { data = try readWorkflowBackendImage(artifact, runID: request.id) }
            else { data = try readWorkflowBackendMedia(artifact, request: request) }
            // The read above checked exact type-specific layout, run owner and no-follow access.
            let relative = String(artifact.url.path.dropFirst(rootURL.path.count + 1))
            payloads.append(.init(path: relative, data: data, mediaType: artifact.mediaType, metadataKey: nil))
        }
        for key in ["recordPath", "mediaRecordPath"] {
            if let value = result.metadata[key] {
                let url = URL(fileURLWithPath: value)
                guard url.standardizedFileURL == url, url.path.hasPrefix(rootURL.path + "/") else { throw ProjectStoreError.unsafePath(value) }
                let relative = String(value.dropFirst(rootURL.path.count + 1)), parts = try ProjectFiles.components(relative)
                guard (3...4).contains(parts.count), parts[0] == "Tasks", ProjectFiles.taskOwner(parts[1]) == request.id,
                      parts.last?.hasSuffix(".json") == true,
                      parts.count == 3 || parts[2] == "job" else { throw ProjectStoreError.unsafePath(value) }
                let data = try ProjectFiles.read(relative: relative, in: rootFD, limit: 8 * 1_024 * 1_024)
                payloads.append(.init(path: relative, data: data, mediaType: nil, metadataKey: key))
            }
        }
        return payloads
    }
}

extension ProjectStore {
    private func readChatState() throws -> (state: ChatState, bytes: Data?) {
        try checkLocation()
        var info = stat()
        if fstatat(rootFD, "quick-chat.json", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw ProjectFiles.error() }
            return (ChatState(), nil)
        }
        // Our indexes are JSON objects. Reject huge truncated/sparse input
        // before allocating its declared size. This is not a chat history quota.
        if info.st_size > ProjectStorageBudget.originalProjectBytes {
            let fd = try ProjectFiles.openRelativeFile("quick-chat.json", in: rootFD)
            defer { Darwin.close(fd) }
            var ends = [UInt8](repeating: 0, count: 2)
            guard pread(fd, &ends[0], 1, 0) == 1, pread(fd, &ends[1], 1, info.st_size - 1) == 1,
                  ends == [123, 125] else { throw ChatLedger.corrupt }
        }
        let data = try ProjectFiles.read(relative: "quick-chat.json", in: rootFD, limit: Int(info.st_size))
        if let cached = chatLedger, cached.bytes == data {
            try cached.verify(in: rootFD)
            return (cached.state, data)
        }
        let ledger = try ChatLedger.decode(data, in: rootFD)
        if !chatWriteBaselineInitialized { chatLedger = ledger }
        return (ledger.state, data)
    }

    /// Count only committed pages reachable from this exact index. A foreign
    /// writer cannot grant us a new publication baseline through inspection.
    public func chatStorageUsage() throws -> ChatStorageUsage {
        let read = try readChatState()
        if let bytes = read.bytes {
            if let ledger = chatLedger, ledger.bytes == bytes { return try ledger.usage() }
            return try ChatLedger.decode(bytes, in: rootFD).usage()
        }
        return .init(usedBytes: 0, largestSessionID: nil, largestSessionBytes: 0, limitBytes: nil)
    }

    /// Older forks omitted terminal facts. Reconcile only an exact historical
    /// attempt. Never substitute the parent's current selection or save status.
    private func recoveringForkEvidence(_ state: ChatState) -> ChatState {
        var loaded = state
        for i in loaded.sessions.indices {
            guard let origin = loaded.sessions[i].originSessionID else { continue }
            let parent = loaded.sessions.first { $0.id == origin }
            for j in loaded.sessions[i].attempts.indices {
                var copy = loaded.sessions[i].attempts[j]
                guard copy.languageEnd == nil || copy.executionRecords == nil else { continue }
                let source = parent?.attempts.first { $0.id == copy.id }
                if let source, source.userMessageID == copy.userMessageID,
                   source.assistantMessageID == copy.assistantMessageID,
                   source.node == copy.node, source.inputs == copy.inputs,
                   source.messagesJSON == copy.messagesJSON, source.rawText == copy.rawText,
                   source.response == copy.response, source.output == copy.output {
                    copy.executionRecords = copy.executionRecords ?? source.executionRecords
                    copy.languageEnd = copy.languageEnd ?? source.languageEnd
                }
                if copy.languageEnd == nil, let output = copy.output,
                   let content = try? workflowLanguageContent(output),
                   content.rawText == copy.rawText, content.response == copy.response {
                    copy.languageEnd = content.end
                }
                if copy.languageEnd == nil, copy.status == .partial {
                    copy.languageEnd = .init(.unknown)
                }
                loaded.sessions[i].attempts[j] = copy
            }
        }
        return loaded
    }

    public var canRestartUnreadableChat: Bool {
        unreadableChatEntry != nil && !chatWriteBaselineInitialized && chatPendingBytes == nil && !isClosed
    }

    /// Move the failed index itself, never the file a directory entry points to.
    /// The absence of an index is the normal, durable empty-chat state.
    func restartUnreadableChat() throws -> String {
        try checkLocation()
        guard canRestartUnreadableChat, let entry = unreadableChatEntry else {
            throw ProjectStoreError.invalidTransition
        }
        _ = try verifyUnchangedManifest()
        let saved = "quick-chat.original-" + UUID().uuidString + ".json"
        guard try ProjectFiles.chatEntry(in: rootFD) == entry else {
            throw ProjectStoreError.externalModification
        }
        guard renameatx_np(rootFD, "quick-chat.json", rootFD, saved, UInt32(RENAME_EXCL)) == 0 else {
            throw ProjectFiles.error()
        }
        unreadableChatEntry = nil
        chatLedger = nil
        guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
        try checkLocation()
        return saved
    }

    public func chatState() throws -> ChatState {
        try checkLocation()
        let entry = chatWriteBaselineInitialized ? nil : try ProjectFiles.chatEntry(in: rootFD)
        let read: (state: ChatState, bytes: Data?)
        do {
            read = try readChatState()
        } catch {
            if !chatWriteBaselineInitialized, !(error is CancellationError),
               let entry, (try? ProjectFiles.chatEntry(in: rootFD)) == entry {
                unreadableChatEntry = entry
            }
            throw error
        }
        unreadableChatEntry = nil
        // A later read (including backup inspection) must not authorize a loaded writer
        // to replace someone else's same-revision edit.
        if !chatWriteBaselineInitialized {
            chatValidatedBytes = read.bytes
            chatWriteBaselineInitialized = true
        }
        return recoveringForkEvidence(read.state)
    }

    /// Admission and publication use exactly the same revision and escaping.
    /// Reserve applies only to new work, never to saving an existing result.
    nonisolated static func chatWrite(_ state: ChatState, after baseRevision: UInt64,
                                      reserve: Int = 0, previous: ChatLedger? = nil,
                                      inline: Bool = false) throws -> ChatLedger {
        guard baseRevision < UInt64.max else {
            throw WorkflowIssue("聊天记录版本已达上限。", code: "chat.error.chatRevisionLimit")
        }
        var value = state; value.revision = baseRevision + 1
        let ledger = try ChatLedger.make(value, previous: previous, inline: inline)
        if let limit = value.storageLimitBytes {
            guard reserve >= 0, reserve <= limit, ledger.byteCount <= limit - reserve else { throw ChatLedger.full }
        }
        return ledger
    }

    struct HistoryRetirement: Sendable {
        let plan: ProjectBackupPlan
        let destination: URL
        let seal: ProjectBackup.RecoverySeal
    }

    /// A failed directory sync or readback leaves the original writer responsible
    /// for saving its retained state against exactly the bytes it published.
    struct UnconfirmedRetirement: Error {
        let cause: any Error
    }

    #if DEBUG
    enum RetirementCheckpoint: Sendable { case beforeVerification, published }
    static let retirementFault = TaskLocal<(@Sendable (RetirementCheckpoint) throws -> Void)?>(wrappedValue: nil)
    #endif

    private func requireRetirement(_ retirement: HistoryRetirement) throws {
        try Task.checkCancellation()
        #if DEBUG
        try Self.retirementFault.get()?(.beforeVerification)
        #endif
        let directory = try ProjectFiles.openDirectory(retirement.destination)
        defer { Darwin.close(directory) }
        try Self.requireExternalParent(directory, outside: rootFD)
        guard !isTemporaryChatStorage, retirement.plan.projectID == manifest.id,
              retirement.plan.revision == manifest.revision, retirement.plan.detachedFrom == nil,
              try workflowState().archive != nil else { throw ProjectStoreError.externalModification }
        // This verifies every file in the sealed plan, including nested inputs.
        try ProjectBackup.requireDraftArchive(retirement.plan, at: retirement.destination, seal: retirement.seal)
    }

    private func confirmRetirement(_ name: String, bytes: Data) throws {
        #if DEBUG
        try Self.retirementFault.get()?(.published)
        #endif
        try checkLocation()
        try verifyUnchangedManifest()
        guard try ProjectFiles.read(relative: name, in: rootFD, limit: bytes.count) == bytes else {
            throw ProjectStoreError.externalModification
        }
    }

    @discardableResult public func saveChatState(_ state: ChatState, expectedRevision: UInt64) throws -> UInt64 {
        try saveChatState(state, expectedRevision: expectedRevision, afterPublication: nil)
    }
    func saveChatState(_ state: ChatState, expectedRevision: UInt64,
                       retiring: HistoryRetirement? = nil,
                       beforeRename: (@Sendable () throws -> Void)? = nil,
                       afterPublication: (@Sendable () throws -> Void)?) throws -> UInt64 {
        try checkLocation(); try state.validate(reusing: chatLedger?.state)
        try verifyUnchangedManifest()
        let expectedBytes = chatValidatedBytes
        let read = try readChatState()
        let previous = read.state
        let ownPublishedFailure = chatPendingBaseRevision == expectedRevision && chatPendingBytes != nil && read.bytes == chatPendingBytes
        guard chatPendingBytes == nil || (retiring == nil && ownPublishedFailure),
              (chatWriteBaselineInitialized || read.bytes == nil || ownPublishedFailure) &&
              (read.bytes == expectedBytes || ownPublishedFailure) else {
            throw ProjectStoreError.externalModification
        }
        // A re-read could otherwise bless a damaged page as a pre-existing fault.
        try chatPendingLedger?.verify(in: rootFD)
        // A failed acknowledgement does not necessarily mean a failed rename.
        // Only sync our exact bytes. A newer edit still needs its own revision.
        if ownPublishedFailure, previous.revision > expectedRevision,
           try Self.chatWrite(state, after: previous.revision - 1, inline: isTemporaryChatStorage).bytes == read.bytes {
            guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
            if let bytes = read.bytes { chatLedger = try ChatLedger.decode(bytes, in: rootFD) }
            chatValidatedBytes = read.bytes; chatWriteBaselineInitialized = true
            chatPendingLedger = nil; chatPendingBaseRevision = nil
            return previous.revision
        }
        guard previous.revision == expectedRevision || ownPublishedFailure, previous.revision < UInt64.max else {
            throw ProjectStoreError.externalModification
        }
        let prior = chatPendingLedger ?? chatLedger
        var value = try Self.chatWrite(state, after: previous.revision, previous: prior, inline: isTemporaryChatStorage)
        try value.stage(in: rootFD, prior: prior)
        let data = value.bytes
        var info = stat()
        let exists = fstatat(rootFD, "quick-chat.json", &info, AT_SYMLINK_NOFOLLOW) == 0
        var published = false
        do {
            try ProjectFiles.publish(in: rootFD, name: "quick-chat.json", replacing: exists,
                                     beforeRename: {
                try beforeRename?()
                if let retiring { try requireRetirement(retiring) }
                try verifyUnchangedManifest()
                guard try readChatState().bytes == read.bytes else { throw ProjectStoreError.externalModification }
                try value.verify(in: rootFD)
                if retiring != nil { try Task.checkCancellation() }
            }, afterRename: { published = true }) { fd in
                try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                if isTemporaryChatStorage { ChatTemporaryStorage.markTemporaryFile(fd, in: rootFD, bytes: data) }
            }
            let publishedIndex = try ProjectFiles.regularFingerprint("quick-chat.json", in: rootFD)
            try afterPublication?()
            if retiring != nil { try confirmRetirement("quick-chat.json", bytes: data) }
            try checkLocation()
            try verifyUnchangedManifest()
            guard try ProjectFiles.read(relative: "quick-chat.json", in: rootFD, limit: data.count) == data,
                  try ProjectFiles.regularFingerprint("quick-chat.json", in: rootFD) == publishedIndex else {
                throw ProjectStoreError.externalModification
            }
            try value.verify(in: rootFD)
        } catch {
            // A failure before rename leaves any preceding unacknowledged write intact.
            if published {
                chatPendingLedger = value; chatPendingBaseRevision = expectedRevision
                if retiring != nil { throw UnconfirmedRetirement(cause: error) }
            }
            throw error
        }
        chatValidatedBytes = data; chatWriteBaselineInitialized = true
        chatLedger = value
        prior?.retire(replacedBy: value, in: rootFD)
        chatPendingLedger = nil; chatPendingBaseRevision = nil
        return value.revision
    }

    public func quickCreationState() throws -> QuickCreationState {
        let read = try readQuickCreationState()
        // Legacy callers share one frozen baseline, as chat callers do. Later inspection
        // cannot adopt external bytes. Controllers carry separate, explicit load tokens.
        if quickLegacyWriteToken == nil {
            quickLegacyWriteToken = quickWriteToken(read, ownerID: quickLegacyOwnerID)
        }
        return read.state
    }
    func loadQuickCreationStateForWriting() throws -> (state: QuickCreationState, token: QuickCreationWriteToken) {
        let read = try readQuickCreationState()
        return (read.state, quickWriteToken(read, ownerID: UUID()))
    }
    private func quickWriteToken(_ read: (state: QuickCreationState, bytes: Data?), ownerID: UUID) -> QuickCreationWriteToken {
        QuickCreationWriteToken(storeID: quickStoreID, ownerID: ownerID, bytes: read.bytes, revision: read.state.revision)
    }
    private func readQuickCreationState() throws -> (state: QuickCreationState, bytes: Data?) {
        try checkLocation()
        var info = stat()
        if fstatat(rootFD, "quick-creation.json", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw ProjectFiles.error() }
            return (QuickCreationState(), nil)
        }
        let data = try ProjectFiles.read(relative: "quick-creation.json", in: rootFD, limit: ProjectStorageBudget.quickBytes)
        try ProjectStorageBudget.checkQuick(data)
        let state = try JSONDecoder().decode(QuickCreationState.self, from: data)
        // Unknown schema-one fields must not disappear during a later normal save.
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let reencoded = try encoder.encode(state)
        func normalized(_ value: Data) throws -> Data {
            try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: value), options: [.sortedKeys, .fragmentsAllowed])
        }
        if data != reencoded, try normalized(data) != normalized(reencoded) {
            throw WorkflowIssue("快速记录含有不能安全保存的扩展或数值，原件未改。", code: "project.failure.quickRecordUnsafeExtensionsOrValues")
        }
        try state.validate(); return (state, data)
    }
    @discardableResult public func saveQuickCreationState(_ state: QuickCreationState, expectedRevision: UInt64) throws -> UInt64 {
        try saveQuickCreationState(state, expectedRevision: expectedRevision, afterPublication: nil)
    }
    func saveQuickCreationState(_ state: QuickCreationState, expectedRevision: UInt64,
                               afterPublication: (@Sendable () throws -> Void)?) throws -> UInt64 {
        // Without a read, only creation of a missing file is permitted. Never lazily
        // authorize replacement of an existing record from the caller's revision alone.
        let token = quickLegacyWriteToken ?? QuickCreationWriteToken(storeID: quickStoreID,
            ownerID: quickLegacyOwnerID, bytes: nil, revision: 0)
        let saved = try saveQuickCreationState(state, expectedRevision: expectedRevision,
            token: token, afterPublication: afterPublication)
        quickLegacyWriteToken = saved
        return saved.revision
    }
    /// A split may have published only the reduced ledger. Acknowledge
    /// that exact publication before retrying an oversized in-memory ledger.
    func confirmDraftPublication(_ token: QuickCreationWriteToken) throws -> QuickCreationWriteToken {
        guard let pending = quickPendingPublication else { return token }
        try checkLocation()
        let read = try readQuickCreationState()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard token.storeID == quickStoreID, token.ownerID == pending.ownerID,
              token.revision == pending.baseRevision, token.bytes == pending.baseBytes,
              read.bytes == pending.bytes, read.state.revision == pending.revision,
              try encoder.encode(read.state) == pending.bytes else {
            throw ProjectStoreError.externalModification
        }
        return try saveQuickCreationState(read.state, expectedRevision: token.revision, token: token)
    }

    func saveQuickCreationState(_ state: QuickCreationState, expectedRevision: UInt64,
                               token: QuickCreationWriteToken, skipUnchanged: Bool = false,
                               retiring: HistoryRetirement? = nil,
                               beforeWrite: (@Sendable () throws -> Void)? = nil,
                               beforeRename: (@Sendable () throws -> Void)? = nil,
                               afterPublication: (@Sendable () throws -> Void)? = nil) throws -> QuickCreationWriteToken {
        try checkLocation(); try state.validate()
        let read = try readQuickCreationState()
        let previous = read.state
        let pending = quickPendingPublication
        let ownPublishedFailure = pending?.ownerID == token.ownerID && pending?.baseRevision == expectedRevision &&
            pending?.baseBytes == token.bytes && pending?.bytes == read.bytes &&
            pending?.revision == previous.revision
        // A later reader may match the disk bytes but cannot acknowledge
        // or replace another writer's still-unconfirmed publication.
        if pending != nil && (retiring != nil || !ownPublishedFailure) {
            throw ProjectStoreError.externalModification
        }
        guard token.storeID == quickStoreID, token.revision == expectedRevision,
              (read.bytes == token.bytes || ownPublishedFailure),
              (previous.revision == expectedRevision || ownPublishedFailure), previous.revision < UInt64.max else {
            throw ProjectStoreError.externalModification
        }
        if token.ownerID == quickLegacyOwnerID, quickLegacyWriteToken == nil {
            quickLegacyWriteToken = token
        }
        var value = state
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        // A controller flush is also a close-time ownership check. Only elide
        // the write after checking the original bytes and the owner's revision.
        // A pending publish still needs its durability/acknowledgment path.
        if skipUnchanged, retiring == nil, pending == nil, afterPublication == nil {
            value.revision = previous.revision
            // Swift equality folds canonically equivalent strings. Keep raw edits.
            if value == previous, try encoder.encode(value) == encoder.encode(previous) {
                return token
            }
        }
        try verifyUnchangedManifest()
        value.revision = previous.revision
        let data: Data
        if ownPublishedFailure, let existing = read.bytes, try encoder.encode(value) == existing {
            // Acknowledge exactly the bytes this token published. A later
            // controller cannot inherit this right by loading revision N+1.
            guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
            try afterPublication?()
            data = existing
        } else {
            value.revision = previous.revision + 1
            data = try value.checkedPublication()
            var info = stat()
            let exists = fstatat(rootFD, "quick-creation.json", &info, AT_SYMLINK_NOFOLLOW) == 0
            var published = false
            do {
                try ProjectFiles.publish(in: rootFD, name: "quick-creation.json", replacing: exists,
                                         beforeRename: {
                    try beforeRename?()
                    if let retiring { try requireRetirement(retiring) }
                    try verifyUnchangedManifest()
                    guard try readQuickCreationState().bytes == read.bytes else { throw ProjectStoreError.externalModification }
                    if retiring != nil || beforeRename != nil { try Task.checkCancellation() }
                }, afterRename: { published = true }) { fd in
                    try beforeWrite?()
                    try data.withUnsafeBytes { try ProjectFiles.writeAll($0, to: fd) }
                }
                try afterPublication?()
                if retiring != nil { try confirmRetirement("quick-creation.json", bytes: data) }
            } catch {
                // A failed temporary write must not replace a previous pending receipt.
                if published {
                    quickPendingPublication = (token.ownerID, expectedRevision, token.bytes, data, value.revision)
                    if retiring != nil { throw UnconfirmedRetirement(cause: error) }
                }
                throw error
            }
        }
        let saved = QuickCreationWriteToken(storeID: quickStoreID, ownerID: token.ownerID,
            bytes: data, revision: value.revision)
        // Keep the legacy API usable after an authorized save of its exact baseline;
        // a new load or a readonly query never advances it to externally changed bytes.
        if quickLegacyWriteToken == nil ||
            (quickLegacyWriteToken?.bytes == token.bytes && quickLegacyWriteToken?.revision == token.revision) {
            quickLegacyWriteToken = QuickCreationWriteToken(storeID: quickStoreID, ownerID: quickLegacyOwnerID,
                bytes: data, revision: value.revision)
        }
        quickPendingPublication = nil
        return saved
    }
    public func workflowAssets(forStepID stepID: UUID) throws -> [WorkflowAssetReference] {
        try editableWorkflow().assets.filter { $0.stepID == stepID }.map(\.reference)
    }

    func workflowAssets(forStepIDs stepIDs: Set<UUID>) throws -> [UUID: [WorkflowAssetReference]] {
        guard !stepIDs.isEmpty else { return [:] }
        var grouped: [UUID: [WorkflowAssetReference]] = [:]
        for record in try editableWorkflow().assets {
            guard let id = record.stepID, stepIDs.contains(id) else { continue }
            grouped[id, default: []].append(record.reference)
        }
        return grouped
    }

    /// Explicit project-to-project publication. Source bytes stay immutable; source IDs are
    /// retained to preserve pitch's frozen audio identity. A collision is rejected, never replaced.
    /// An implicit chat transfer must not import the private response behind a
    /// plain derived asset. Check the entire bounded closure before any write.
    func validateChatTransfer(_ reference: WorkflowAssetReference) throws {
        try checkLocation()
        try verifyUnchangedManifest()
        let archive = try editableWorkflow()
        var queue = [reference], seen = Set<WorkflowAssetReference>()
        while let ref = queue.popLast() {
            try Task.checkCancellation()
            guard seen.insert(ref).inserted else { continue }
            guard seen.count <= 128, let record = archive.assets.first(where: { $0.reference == ref }),
                  let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
                  asset.mediaType != WorkflowTextResponseFile.mediaType, record.metadata["textResponse.v1"] == nil else {
                throw WorkflowIssue("Export the result separately before attaching it.", code: "chat.error.attachmentNeedsConversion")
            }
            queue.append(contentsOf: record.parents)
        }
    }

    /// Owned by one collection operation across actor suspensions. Pin each new
    /// inode until publication or rollback so an inode number cannot be recycled.
    final class CollectionStaging {
        fileprivate let target: WorkflowController.CollectionTarget
        fileprivate var assets: [WorkflowPublishedAsset] = []
        fileprivate var files: [(id: UUID, name: String, fd: Int32, identity: AssetFileFingerprint, hash: String)] = []
        fileprivate init(_ target: WorkflowController.CollectionTarget) { self.target = target }
        deinit { for file in files { Darwin.close(file.fd) } }

        // A surviving identical file must remain reusable after interruption.
        // Notes and chords encode the destination versions of their parents.
        fileprivate func version(assetID: UUID, source: String?, hash: String) -> UUID {
            let key = "\(target.instanceID)/\(target.sourceInstanceID)/\(assetID)/\(source ?? "")/\(hash)"
            var bytes = Array(SHA256.hash(data: Data(key.utf8)))
            bytes[6] = (bytes[6] & 0x0f) | 0x80
            bytes[8] = (bytes[8] & 0x3f) | 0x80
            return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        }
    }

    private func discardUnpublishedCollection(_ staging: CollectionStaging) {
        guard !staging.files.isEmpty, pendingManifest == nil,
              (try? checkLocation()) != nil, (try? verifyUnchangedManifest()) != nil else { return }
        for file in staging.files.reversed() {
            let path = "WorkflowAssets/\(file.id.uuidString)"
            guard !manifest.assets.contains(where: { $0.id == file.id ||
                $0.relativePath.caseInsensitiveCompare(path + "/" + file.name) == .orderedSame }),
                let folder = try? ProjectFiles.openRelativeDirectory(path, in: rootFD) else { continue }
            defer { Darwin.close(folder) }
            var held = stat(), named = stat()
            guard fstat(file.fd, &held) == 0, held.st_nlink == 1, held.st_mode & S_IFMT == S_IFREG,
                  AssetFileFingerprint(held) == file.identity, plainSnapshot(file.fd),
                  let bytes = try? ProjectFiles.read(relative: file.name, in: folder, limit: Int(held.st_size)),
                  Self.workflowHash(bytes) == file.hash,
                  fstatat(folder, file.name, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_nlink == 1,
                  named.st_mode & S_IFMT == S_IFREG, AssetFileFingerprint(named) == file.identity else { continue }
            if unlinkat(folder, file.name, 0) == 0 { _ = fsync(folder) }
        }
    }

    // Reject conflicting identities anywhere in the dependency closure before
    // writing parent one. The copy pass still checks actual bytes and remapping.
    private func preflightCollection(_ target: WorkflowController.CollectionTarget, origin: WorkflowArchive) throws {
        let local = try editableWorkflow()
        guard local.assetCollection != nil, target.instanceID == manifest.effectiveInstanceID,
              target.name == manifest.name else {
            throw WorkflowIssue("Collection target changed.", code: "container.issue.targetChanged")
        }
        var pending = [target.source], seen = Set<WorkflowAssetReference>()
        while let ref = pending.popLast() {
            try Task.checkCancellation()
            guard seen.insert(ref).inserted else { continue }
            guard seen.count <= 128, let original = origin.assets.first(where: { $0.reference == ref }) else {
                throw WorkflowIssue("Invalid collection dependencies.", code: "project.failure.assetSourceCopyScopeExceeded")
            }
            pending.append(contentsOf: original.parents)
            if manifest.assets.contains(where: { $0.id == ref.assetID }) {
                guard let existing = local.assets.first(where: { $0.reference.assetID == ref.assetID }),
                      existing == original || (existing.operationID == "d.asset.explicit-copy" &&
                        existing.metadata["copiedFromProject"] == ref.projectID.uuidString &&
                        existing.metadata["copiedFromVersion"] == ref.version.uuidString &&
                        existing.metadata["copiedFromSHA256"] == ref.sha256) else {
                    throw WorkflowIssue("Collection source conflict.", code: "project.failure.destinationAssetOriginConflict")
                }
            }
        }
    }

    public func copyWorkflowAsset(_ reference: WorkflowAssetReference, from source: ProjectStore,
                                  forChat: Bool = false) async throws -> WorkflowAssetReference {
        try await copyWorkflowAsset(reference, from: source, forChat: forChat, collecting: nil)
    }

    func copyWorkflowAsset(_ reference: WorkflowAssetReference, from source: ProjectStore,
                           forChat: Bool = false, collecting target: WorkflowController.CollectionTarget?) async throws -> WorkflowAssetReference {
        if source === self { _ = try workflowData(reference); return reference }
        if let target {
            let origin = await source.snapshot()
            guard !forChat, target.source == reference, reference.projectID == origin.id,
                  target.sourceInstanceID == origin.effectiveInstanceID,
                  target.sourceInstanceID != target.instanceID, target.instanceID == manifest.effectiveInstanceID,
                  target.name == manifest.name else {
                throw WorkflowIssue("Collection target changed.", code: "container.issue.targetChanged")
            }
        }
        let staging = target.map(CollectionStaging.init)
        var publishedCollection = false
        defer { if let staging, !publishedCollection { discardUnpublishedCollection(staging) } }
        var visited: [WorkflowAssetReference: WorkflowAssetReference] = [:]
        var active = Set<WorkflowAssetReference>()
        var published = false
        func copy(_ ref: WorkflowAssetReference, into store: isolated ProjectStore, staging: CollectionStaging?) async throws -> WorkflowAssetReference {
            try Task.checkCancellation()
            if let existing = visited[ref] { return existing }
            guard visited.count + active.count < 128, active.insert(ref).inserted else { throw WorkflowIssue("素材来源循环或超过一次复制的安全范围。", code: "project.failure.assetSourceCopyScopeExceeded") }
            defer { active.remove(ref) }
            let snapshot = try await source.workflowCopySnapshot(ref)
            if forChat, snapshot.asset.mediaType == WorkflowTextResponseFile.mediaType ||
                snapshot.record.metadata["textResponse.v1"] != nil {
                throw WorkflowIssue("Private response parent.", code: "chat.error.attachmentNeedsConversion")
            }
            if target == nil, let existing = try store.editableWorkflow().assets.first(where: { $0.reference.assetID == ref.assetID }) {
                // An independent restore preserves exact historical versions. Resolve in this
                // store, never by logical project ID alone, and verify its own bytes.
                if existing.reference == ref {
                    _ = try store.workflowData(ref); visited[ref] = ref; return ref
                }
                guard existing.metadata["copiedFromProject"] == ref.projectID.uuidString,
                      existing.metadata["copiedFromVersion"] == ref.version.uuidString,
                      existing.metadata["copiedFromSHA256"] == ref.sha256 else { throw WorkflowIssue("目标已有不同来源的同身份素材；未覆盖。", code: "project.failure.destinationAssetOriginConflict") }
                _ = try store.workflowData(existing.reference); visited[ref] = existing.reference; return existing.reference
            }
            var parents: [WorkflowAssetReference] = []
            for parent in snapshot.record.parents { parents.append(try await copy(parent, into: store, staging: staging)) }
            var data = snapshot.data
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            if ref.kind == .notes {
                var value = try WorkflowNoteSequence(datum: JSONDecoder().decode(WorkflowDatum.self, from: data))
                value.sources = try value.sources.map { original in guard let mapped = visited[original] else { throw WorkflowIssue("音符来源缺少已复制父项。", code: "project.failure.noteSourceCopiedParentMissing") }; return mapped }
                data = try encoder.encode(value.datum())
            } else if ref.kind == .chords {
                var value = try WorkflowChordTrack(datum: JSONDecoder().decode(WorkflowDatum.self, from: data))
                value.sources = try value.sources.map { original in guard let mapped = visited[original] else { throw WorkflowIssue("和弦来源缺少已复制父项。", code: "project.failure.chordSourceCopiedParentMissing") }; return mapped }
                data = try encoder.encode(value.datum())
            }
            var details = snapshot.record.metadata
            details["copiedFromProject"] = ref.projectID.uuidString
            details["copiedFromVersion"] = ref.version.uuidString
            details["copiedFromSHA256"] = ref.sha256
            details["sourceOperation"] = snapshot.record.operationID
            if target != nil, let existing = try store.editableWorkflow().assets.first(where: { $0.reference.assetID == ref.assetID }) {
                // Legacy origin strings alone cannot authorize reuse. Rebuild the expected
                // local version (including remapped structured parents) from verified inputs.
                let exact = existing == snapshot.record
                let mapped = existing.operationID == "d.asset.explicit-copy" &&
                    existing.metadata == details && existing.parents == parents &&
                    existing.request == snapshot.record.request && existing.reference.kind == ref.kind
                guard exact || mapped, try store.workflowData(existing.reference) == (exact ? snapshot.data : data) else {
                    throw WorkflowIssue("Collection source conflict.", code: "project.failure.destinationAssetOriginConflict")
                }
                visited[ref] = existing.reference
                return existing.reference
            }
            var verifiedVideo: VideoAssetMetadata?
            if ref.kind == .video {
                let staged = try store.stageWorkflowMedia(data, assetID: ref.assetID, suffix: "mp4", limit: 512 * 1_024 * 1_024,
                                                    collection: staging)
                if let request = snapshot.record.request, case .video(let video) = request.input {
                    verifiedVideo = try await VideoMediaInspector.inspect(at: staged, expected: video)
                } else {
                    verifiedVideo = try await VideoMediaInspector.inspectImported(at: staged)
                }
            }
            // Actor awaits above allow another publication. Recheck provenance immediately
            // before synchronous commit; same media bytes do not imply the same source/version.
            if let existing = try store.editableWorkflow().assets.first(where: { $0.reference.assetID == ref.assetID }) {
                guard target == nil, existing.metadata["copiedFromProject"] == ref.projectID.uuidString,
                      existing.metadata["copiedFromVersion"] == ref.version.uuidString,
                      existing.metadata["copiedFromSHA256"] == ref.sha256 else { throw WorkflowIssue("复制期间目标身份已有不同来源，未替换。", code: "project.failure.copyDestinationIdentityOriginChanged") }
                _ = try store.workflowData(existing.reference); visited[ref] = existing.reference; return existing.reference
            }
            try Task.checkCancellation()
            let result = try store.publishWorkflowAsset(data: data, mediaType: snapshot.asset.mediaType,
                metadata: snapshot.asset.metadata, name: snapshot.asset.name, parents: parents,
                operationID: "d.asset.explicit-copy", stepID: nil, request: snapshot.record.request,
                details: details, assetID: ref.assetID, checkpoint: nil, verifiedVideo: verifiedVideo,
                copiedAudioOrigin: snapshot.asset.metadata.audio?.origin, copiesPinnedImage: ref.kind == .image,
                stagedCollection: staging)
            if let staging { staging.assets.append(result) } else { published = true }
            visited[ref] = result.record.reference; return result.record.reference
        }
        if let target, let staging {
            let origin = try await source.editableWorkflow()
            try preflightCollection(target, origin: origin)
            let destination = try await copy(reference, into: self, staging: staging)
            let stagedAssets = staging.assets
            var archive = try editableWorkflow()
            guard target.instanceID == manifest.effectiveInstanceID, target.name == manifest.name,
                  let collection = archive.assetCollection,
                  Set(manifest.assets.map(\.id)).isDisjoint(with: stagedAssets.map { $0.asset.id }),
                  Set(stagedAssets.map { $0.asset.id }).count == stagedAssets.count else {
                throw WorkflowIssue("Collection target changed.", code: "container.issue.targetChanged")
            }
            let items = archive.quickCollections ?? []
            let item = QuickCollectionRecord(target: target, destination: destination,
                                             saved: collection.contains(.asset(destination)))
            if let existing = items.first(where: { $0.target.operationID == target.operationID }) {
                guard existing == item else {
                    throw WorkflowIssue("Stale collection operation.", code: "container.issue.targetChanged")
                }
                return destination
            }
            // No more suspensions. Verify each staged file once, including
            // upstream files another actor turn might have changed or removed.
            for staged in stagedAssets {
                guard let format = WorkflowMediaFormat.descriptor(staged.asset.mediaType) else {
                    throw ProjectStoreError.missingAsset
                }
                let bytes = try readAssetData(staged.asset, limit: format.maximumBytes, cancellable: true)
                try verifyWorkflowDigest(bytes, reference: staged.record.reference)
            }
            try Task.checkCancellation()
            archive.assets.append(contentsOf: stagedAssets.map(\.record))
            archive.quickCollections = items.filter { $0.destination != destination } + [item]
            archive.revision = UUID()
            try commitCollection(archive, assets: manifest.assets + stagedAssets.map(\.asset), item: item, registering: false)
            publishedCollection = true
            return destination
        }
        do { return try await copy(reference, into: self, staging: staging) }
        catch is CancellationError where published {
            throw WorkflowIssue("Cancelled after publishing dependencies.", code: "workflow.issue.collectionCopyRetained")
        } catch where published {
            var cause = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription,
                code: "workflow.stepStatus.failed", arguments: WorkflowIssue.causeArguments(for: error))
            var args = cause.arguments ?? [:]
            args["copyRetained"] = "true"
            cause.arguments = args
            throw cause
        }
    }
    func selectedTemporaryText(_ ref: WorkflowAssetReference) throws -> Data {
        guard isTemporaryChatStorage, ref.kind == .text, ref.projectID == manifest.id,
              let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
              ["text/plain", "text/markdown"].contains(asset.mediaType),
              let format = WorkflowMediaFormat.descriptor(asset.mediaType),
              let record = try editableWorkflow().assets.first(where: { $0.reference == ref }),
              record.metadata["textResponse.v1"] == nil else {
            throw WorkflowIssue("Select the answer text.", code: "chat.error.attachmentNeedsConversion")
        }
        let data = try readAssetData(asset, limit: format.maximumBytes, cancellable: true)
        try verifyWorkflowDigest(data, reference: ref)
        return data
    }

    private func workflowCopySnapshot(_ ref: WorkflowAssetReference) throws -> (data: Data, asset: ProjectAsset, record: WorkflowAssetRecord) {
        guard !isTemporaryChatStorage else {
            throw WorkflowIssue("Temporary provenance.", code: "project.failure.temporarySessionBackupRequiresExplicitSave")
        }
        let data = try workflowData(ref)
        guard let asset = manifest.assets.first(where: { $0.id == ref.assetID }),
              let record = try editableWorkflow().assets.first(where: { $0.reference == ref }) else { throw ProjectStoreError.missingAsset }
        return (data, asset, record)
    }
}

extension ProjectStore {
    /// Media and project metadata are always included. Model weights are opt-in and held
    /// under the same usage leases as other file operations; caches are never included.
    public func createBackup(at destination: URL, modelLibrary: ModelLibrary? = nil,
                             includingModels modelIDs: [ModelID] = [],
                             allowIncomplete: Bool = false) async throws -> ProjectBackupReceipt {
        var leases = [ModelUsageLease]()
        do {
            var dependencies = [ProjectBackupModelDependency](), files = [ProjectBackupInput]()
            if !modelIDs.isEmpty {
                guard let modelLibrary else { throw ModelLibraryError.unavailable("模型库不可用；未创建缺少已选择权重的备份。", presentationCode: "model.failure.backupLibraryUnavailable") }
                for id in Set(modelIDs) {
                    try Task.checkCancellation()
                    let lease = try await modelLibrary.acquireForBackup(id); leases.append(lease)
                    let entry = try await modelLibrary.catalogEntry(for: id)
                    dependencies.append(.init(catalogID: entry.id, revision: entry.revision, files: entry.files, relativeRoot: "Models/" + id.description))
                    let root = try ModelDirectory(lease.reference.directory)
                    for file in entry.files {
                        try Task.checkCancellation()
                        let digest: String
                        if file.digestAlgorithm == .sha256 { digest = file.sha256 }
                        else {
                            // Git blob digests occur on small configuration/tokenizer files.
                            // The backup format uses SHA-256; validate the catalog digest first.
                            let data = try root.read(file.path, maximum: 32 * 1024 * 1024)
                            var git = Insecure.SHA1(); git.update(data: Data("blob \(file.size)\0".utf8)); git.update(data: data)
                            guard data.count == file.size,
                                  git.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256.lowercased() else {
                                throw ModelLibraryError.integrity("模型配置与固定版本不符：\(file.path)", presentationCode: "model.failure.fixedConfigurationMismatch", arguments: ["path": String(describing: file.path)])
                            }
                            digest = AssetLocationFiles.hash(data)
                        }
                        files.append(.init(relativePath: "Models/" + id.description + "/" + file.path,
                            sourceURL: root.url.appendingPathComponent(file.path), data: nil,
                            sha256: digest, byteCount: file.size))
                    }
                }
            }
            let plan = try backupPlan(modelDependencies: dependencies, modelFiles: files)
            let receipt = try await ProjectBackup.create(plan, at: destination, allowIncomplete: allowIncomplete)
            if let modelLibrary { for lease in leases { await modelLibrary.release(lease) } }
            return receipt
        } catch {
            if let modelLibrary { for lease in leases { await modelLibrary.release(lease) } }
            throw error
        }
    }

    /// Captures one actor revision. Published files are copied later against their fixed digests;
    /// mutable external inputs are snapshotted now. No caches or device bookmarks are portable.
    public func backupPlan(modelDependencies: [ProjectBackupModelDependency] = [],
                           modelFiles: [ProjectBackupInput] = []) throws -> ProjectBackupPlan {
        guard !isTemporaryChatStorage else { throw WorkflowIssue("临时会话不进入常规备份；请显式保存需要的成果。", code: "project.failure.temporarySessionBackupRequiresExplicitSave") }
        try checkLocation(); try verifyUnchangedManifest(); try Task.checkCancellation()
        var portable = manifest
        var inputs = [ProjectBackupInput](), missing = [String]()
        let archive = try workflowState().archive
        let fixedDigests = Dictionary(uniqueKeysWithValues: (archive?.assets ?? []).map { ($0.reference.assetID, $0.reference.sha256) })
        let revisions = Set(manifest.jobs.compactMap { $0.request.model.revision } + (archive?.assets ?? []).compactMap { $0.request?.model.revision })
        var choices = Set<String>()
        func inspect(_ graph: WorkflowGraph, depth: Int = 0) {
            guard depth <= 16 else { return }
            for node in graph.nodes {
                if let choice = node.parameters["modelID"]?.string { choices.insert(choice) }
                switch node.control {
                case .branch(_, let then, let otherwise): inspect(then, depth: depth + 1); inspect(otherwise, depth: depth + 1)
                case .map(let body, _), .loop(let body, _, _, _): inspect(body, depth: depth + 1)
                default: break
                }
            }
        }
        for graph in (archive?.graphs ?? []) + (archive?.tools ?? []).map(\.graph) { inspect(graph) }
        var dependencies = modelDependencies
        for entry in try ModelCatalog.entries() where revisions.contains(entry.revision) || entry.workflowIdentity.map(choices.contains) == true {
            if !dependencies.contains(where: { $0.catalogID == entry.id && $0.revision == entry.revision }) {
                dependencies.append(.init(catalogID: entry.id, revision: entry.revision, files: entry.files))
            }
        }
        func inline(_ path: String, _ data: Data) {
            inputs.append(.init(relativePath: path, sourceURL: nil, data: data,
                                sha256: AssetLocationFiles.hash(data), byteCount: UInt64(data.count)))
        }
        if let pointer = manifest.workflowSnapshot {
            _ = try workflowState()
            let bytes = try ProjectFiles.read(relative: pointer.relativePath, in: rootFD, limit: pointer.byteCount)
            guard bytes.count == pointer.byteCount, AssetLocationFiles.hash(bytes) == pointer.sha256 else { throw ProjectStoreError.externalModification }
            inline(pointer.relativePath, bytes)
            inputs += try workflowHistoryInputs(bytes)
        }
        if let bytes = try readQuickCreationState().bytes { inline("quick-creation.json", bytes) }
        if let bytes = try readChatState().bytes {
            inline("quick-chat.json", bytes)
            try ChatLedger.includeHistory(for: bytes, in: rootFD, inline)
        }
        try Self.includeRecoveredConversation(in: rootFD, inline)
        for index in manifest.assets.indices {
            try Task.checkCancellation()
            let asset = manifest.assets[index]
            portable.assets[index].fileLocations = nil
            guard let format = WorkflowMediaFormat.descriptor(asset.mediaType) else {
                missing.append(asset.relativePath); continue
            }
            do {
                let data = try readAssetData(asset, limit: format.maximumBytes)
                let digest = AssetLocationFiles.hash(data)
                let archiveDigest = fixedDigests[asset.id]
                let expected = [asset.fileLocations?.sha256, archiveDigest, asset.metadata.imageContentSHA256,
                    asset.metadata.audio?.contentSHA256, asset.metadata.video?.contentSHA256,
                    asset.metadata.pitch?.contentSHA256].compactMap { $0 }
                guard expected.allSatisfy({ $0 == digest }) else { throw ProjectStoreError.externalModification }
                let url = try registeredAssetURL(for: asset)
                inputs.append(.init(relativePath: asset.relativePath, sourceURL: url, data: nil,
                                    sha256: digest, byteCount: UInt64(data.count)))
            } catch is CancellationError { throw CancellationError() }
            catch { missing.append(asset.relativePath) }
        }
        // A reservation may describe a currently recording/unfinished file. Never copy it as ready.
        missing.append(contentsOf: manifest.pendingAudioCaptures.map(\.relativePath))
        portable.pendingAudioCaptures = []
        inline(Self.manifestFilename, try ProjectFiles.manifestData(portable))
        inputs.append(contentsOf: modelFiles)
        try verifyUnchangedManifest()
        return .init(projectID: manifest.id, revision: manifest.revision, files: inputs,
                     modelDependencies: dependencies, missing: Array(Set(missing)).sorted())
    }

    // Only rescue files produced by chatSessionBackupPlan belong to a second backup.
    // Never adopt unrelated siblings or merge the rescue into the size-limited live chat.
    static func includeRecoveredConversation(in rootFD: Int32, _ add: (String, Data) throws -> Void) throws {
        var info = stat()
        guard fstatat(rootFD, "Recovery", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw ProjectFiles.error()
        }
        let directory = try ProjectFiles.openRelativeDirectory("Recovery", in: rootFD)
        defer { Darwin.close(directory) }
        guard fstatat(directory, "conversation.json", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT {
                let names = try ProjectFiles.directoryNames(directory)
                if Set(names).isDisjoint(with: ["draft.txt", "messages", "attempts"]) { return }
            }
            throw ProjectBackupError.integrity("Recovery/conversation.json")
        }
        let raw = try ProjectFiles.read(relative: "conversation.json", in: directory,
                                        limit: Int.max, cancellable: true)
        let chat = try JSONDecoder().decode(ChatState.self, from: raw)
        try chat.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard chat.sessions.count == 1, let session = chat.sessions.first,
              chat.selectedSessionID == session.id, try encoder.encode(chat) == raw else {
            throw ProjectBackupError.integrity("Recovery/conversation.json")
        }
        try add("Recovery/conversation.json", raw)
        func include(_ path: String, _ text: String) throws {
            try Task.checkCancellation()
            let bytes = try ProjectFiles.read(relative: path, in: directory,
                                              limit: text.utf8.count, cancellable: true)
            guard bytes.elementsEqual(text.utf8) else { throw ProjectBackupError.integrity("Recovery/" + path) }
            try add("Recovery/" + path, bytes)
        }
        try include("draft.txt", session.draft)
        for (index, message) in session.messages.enumerated() {
            try include("messages/\(index)-\(message.id).txt",
                        session.selectedAnswer(messageID: message.id)?.text ?? message.text)
        }
        for attempt in session.attempts where !attempt.rawText.isEmpty {
            try include("attempts/\(attempt.id).txt", attempt.rawText)
        }
    }

    /// A recoverable single-session package uses the existing backup container. Only
    /// selected immutable dependency bytes are copied; unrelated projects/graphs,
    /// preferences, bookmarks, and model weights never enter this projection.
    public func chatSessionBackupPlan(sessionID: UUID, expectedChatRevision: UInt64) throws -> ProjectBackupPlan {
        try chatSessionBackupPlan(sessionID: sessionID, expectedChatRevision: expectedChatRevision, recovery: nil)
    }

    // A rescue may read the last version this writer verified. It must never
    // adopt a foreign sidecar just because its revision number is unchanged.
    func localChatBaseline(revision: UInt64) throws -> ChatState {
        try checkLocation()
        guard chatWriteBaselineInitialized, chatPendingBytes == nil else {
            throw ProjectStoreError.externalModification
        }
        let local = chatLedger?.state ?? ChatState()
        guard chatLedger?.bytes == chatValidatedBytes else { throw ProjectStoreError.externalModification }
        guard local.revision == revision else { throw ProjectStoreError.externalModification }
        return recoveringForkEvidence(local)
    }

    private func conflictStamp(chat: Data?) throws -> ProjectBackupPlan.ConflictStamp {
        let bytes = try ProjectStorageBudget.readManifest(in: rootFD)
        return .init(manifest: AssetLocationFiles.hash(bytes), chat: chat.map { AssetLocationFiles.hash($0) })
    }

    private func conflictFiles() throws -> [AssetFileFingerprint?] {
        try [Self.manifestFilename, "quick-chat.json"].map { name in
            var info = stat()
            if fstatat(rootFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if name == "quick-chat.json", errno == ENOENT { return nil }
                throw ProjectFiles.error()
            }
            return AssetFileFingerprint(info)
        }
    }

    func verifiedChatBaseline(revision: UInt64, detachedPlan: ProjectBackupPlan? = nil) throws -> ChatState {
        try checkLocation()
        if let detachedPlan {
            // A detached confirmation only resets the local projection. Do not
            // reconcile pendingManifest or adopt the external writer's baseline.
            let frozen = pendingManifest?.value ?? manifest
            let local = try localChatBaseline(revision: revision)
            let before = try conflictFiles()
            guard !isTemporaryChatStorage, detachedPlan.detachedFrom == rootURL,
                  detachedPlan.projectID == frozen.id, detachedPlan.revision == frozen.revision,
                  let stamp = detachedPlan.conflictStamp,
                  try conflictStamp(chat: readChatState().bytes) == stamp,
                  try conflictFiles() == before else {
                throw ProjectStoreError.externalModification
            }
            return local
        } else {
            try verifyUnchangedManifest()
        }
        let disk = try readChatState()
        guard chatWriteBaselineInitialized, chatPendingBytes == nil,
              disk.bytes == chatValidatedBytes, disk.state.revision == revision else {
            throw ProjectStoreError.externalModification
        }
        return recoveringForkEvidence(disk.state)
    }

    // A recovery snapshot is only used to build a new, independent backup.
    // It never authorizes an update to this project's write baseline.
    private func portableArchive(_ archive: WorkflowArchive, detached: ProjectManifest? = nil) throws -> ([ProjectAsset], [ProjectBackupInput], Data) {
        let known = Dictionary(uniqueKeysWithValues: (detached ?? manifest).assets.map { ($0.id, $0) })
        var assets: [ProjectAsset] = [], files: [ProjectBackupInput] = []
        var missing: [String] = []
        for record in archive.assets {
            try Task.checkCancellation()
            guard var asset = known[record.reference.assetID],
                  let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw ProjectStoreError.missingAsset }
            let data: Data
            do { data = try readAssetData(asset, limit: format.maximumBytes) }
            catch is CancellationError { throw CancellationError() }
            catch {
                missing.append(asset.relativePath)
                continue
            }
            guard AssetLocationFiles.hash(data) == record.reference.sha256 else { throw ProjectStoreError.externalModification }
            // Do not populate AssetInputs in a project owned by another writer.
            let source: URL
            var scoped: AssetFileLocation?
            if detached == nil { source = try assetURL(for: asset) }
            else if let locations = asset.fileLocations,
                    let location = locations.locations.first(where: { $0.id == locations.preferredLocationID }),
                    location.role != .projectCopy {
                scoped = location
                source = try AssetLocationFiles.withResolved(location) { $0 }
            } else {
                source = rootURL.appendingPathComponent(asset.relativePath)
            }
            // Physical placement is local to this restored copy; logical asset IDs,
            // media metadata, request snapshots and provenance remain unchanged.
            if asset.metadata.audio?.origin != .microphone {
                asset.relativePath = "WorkflowAssets/\(asset.id.uuidString)/content.\(format.suffix)"
            } // A microphone original keeps its checked Audio/<id>/source.caf location and origin.
            asset.jobID = nil; asset.fileLocations = nil
            assets.append(asset)
            var input = ProjectBackupInput(relativePath: asset.relativePath, sourceURL: source, data: nil,
                sha256: record.reference.sha256, byteCount: UInt64(data.count))
            input.scopedSource = scoped
            files.append(input)
        }
        guard missing.isEmpty else {
            throw WorkflowIssue("Missing required assets: " + missing.joined(separator: ", "),
                                code: "project.failure.requiredArchiveAssets", arguments: ["count": String(missing.count)])
        }
        try validateWorkflowArchive(archive, assets: assets)
        let archiveData = try Self.workflowBytes(archive)
        return (assets, files, archiveData)
    }

    /// Single-run recovery uses only frozen references and their provenance.
    /// It never makes the complete project portable by dropping missing files.
    func quickRunBackupPlan(_ ledger: QuickCreationState, token: QuickCreationWriteToken) throws -> ProjectBackupPlan {
        try checkLocation()
        try verifyUnchangedManifest()
        let live = try readQuickCreationState()
        guard !isTemporaryChatStorage, token.storeID == quickStoreID, token.bytes == live.bytes,
              token.revision == live.state.revision, quickPendingPublication == nil,
              let original = try workflowState().archive else { throw ProjectStoreError.externalModification }
        try ledger.validate()
        let bytes = try ledger.checkedPublication()
        var references = [WorkflowAssetReference]()
        // An editable draft can have newer attachments than any frozen run,
        // including nested data values, or have no run at all.
        for draft in ledger.drafts {
            references.append(contentsOf: try draft.archiveReferences())
        }
        for run in ledger.runs {
            for value in Array(run.draft.inputs.values) + Array(run.outputs.values) {
                references.append(contentsOf: WorkflowAssetContainer.references(in: value))
            }
            references.append(contentsOf: run.candidates.compactMap(\.asset))
        }
        let records = Dictionary(uniqueKeysWithValues: original.assets.map { ($0.reference.assetID, $0) })
        var ids = Set<UUID>()
        while let ref = references.popLast() {
            try Task.checkCancellation()
            guard let record = records[ref.assetID], record.reference == ref else { throw ProjectStoreError.missingAsset }
            if ids.insert(ref.assetID).inserted { references.append(contentsOf: record.parents) }
        }
        var subset = WorkflowArchive(revision: original.revision, assets: original.assets.filter { ids.contains($0.reference.assetID) })
        subset.version = original.version
        let (assets, packaged, data) = try portableArchive(subset)
        guard data.count <= ProjectStorageBudget.workflowLimit(runs: 0, graphs: 0, assets: subset.assets.count),
              ProjectStorageBudget.boundedStructure(data, originalLimit: ProjectStorageBudget.originalProjectBytes) else {
            throw WorkflowIssue("Quick recovery exceeds the archive limit.", code: "project.failure.quickRecordSizeLimit")
        }
        let pointer = WorkflowSnapshotPointer(generation: UUID(), byteCount: data.count, sha256: AssetLocationFiles.hash(data))
        var portable = ProjectManifest(revision: manifest.revision, id: manifest.id,
                                       name: manifest.name, createdAt: manifest.createdAt, assets: assets)
        portable.workflowSnapshot = pointer
        try ProjectFiles.validate(portable)
        var files = packaged
        for (path, content) in [(pointer.relativePath, data), ("quick-creation.json", bytes),
                                (Self.manifestFilename, try ProjectFiles.manifestData(portable))] {
            files.append(.init(relativePath: path, sourceURL: nil, data: content,
                               sha256: AssetLocationFiles.hash(content), byteCount: UInt64(content.count)))
        }
        let models = Set(ledger.runs.compactMap { $0.draft.node.parameters["modelID"]?.string })
            .union(ledger.drafts.compactMap { $0.node.parameters["modelID"]?.string })
        let revisions = Set(subset.assets.compactMap { $0.request?.model.revision })
        let dependencies = try ModelCatalog.entries().filter {
            revisions.contains($0.revision) || $0.workflowIdentity.map(models.contains) == true
        }.map { ProjectBackupModelDependency(catalogID: $0.id, revision: $0.revision, files: $0.files) }
        try verifyUnchangedManifest()
        return .init(projectID: manifest.id, revision: manifest.revision, files: files, modelDependencies: dependencies)
    }

    func chatSessionBackupPlan(sessionID: UUID, expectedChatRevision: UInt64, recovery: ChatState?,
                               allowDetached: Bool = false,
                               pendingAnswer: WorkflowServices.PendingChatPublication? = nil) throws -> ProjectBackupPlan {
        guard !isTemporaryChatStorage else { throw WorkflowIssue("临时会话不进入常规备份。", code: "project.failure.temporarySessionExcludedFromBackup") }
        try checkLocation(); try Task.checkCancellation()
        let captured = try readChatState()
        guard chatWriteBaselineInitialized else { throw ProjectStoreError.externalModification }
        let changedChat = captured.bytes != chatValidatedBytes
        let stamp = try allowDetached ? conflictStamp(chat: captured.bytes) : nil
        let detached: ProjectManifest?
        do {
            try verifyUnchangedManifest()
            if changedChat { throw ProjectStoreError.externalModification }
            detached = nil
        } catch ProjectStoreError.externalModification where allowDetached && recovery != nil {
            // Only our previously validated state can supply a rescue. Never adopt
            // the other writer's manifest, advance our revision or clear a receipt.
            detached = pendingManifest?.value ?? self.manifest
        }
        let manifest = detached ?? self.manifest
        if let recovery {
            guard (detached != nil || pendingManifest == nil), chatPendingBytes == nil, recovery.revision == expectedChatRevision else {
                throw ProjectStoreError.externalModification
            }
            try recovery.validate()
        }
        if detached != nil {
            _ = try localChatBaseline(revision: expectedChatRevision)
        } else {
            guard captured.state.revision == expectedChatRevision else { throw ProjectStoreError.externalModification }
        }
        var chat = recovery ?? recoveringForkEvidence(captured.state)
        let stored = try readWorkflowState(for: manifest)
        guard let archive = stored.archive else {
            throw WorkflowIssue(stored.readOnlyReason ?? "The source workflow archive could not be interpreted.",
                                code: "chat.issue.backupWorkflowUnavailable")
        }
        if let pendingAnswer {
            // The failed publisher never returned a reference. Only the frozen
            // manifest can prove that these exact bytes made it past rename.
            guard detached != nil, pendingManifest != nil,
                  let i = chat.sessions.firstIndex(where: { $0.id == sessionID }),
                  let j = chat.sessions[i].attempts.firstIndex(where: { $0.id == pendingAnswer.stepID }),
                  let record = archive.assets.first(where: { $0.reference.assetID == pendingAnswer.assetID }),
                  record.stepID == pendingAnswer.stepID, record.request?.id == pendingAnswer.requestID,
                  record.operationID == chat.sessions[i].attempts[j].node.operationID,
                  record.reference.projectID == manifest.id, record.reference.kind == .text,
                  record.reference.sha256 == pendingAnswer.sha256,
                  manifest.assets.contains(where: { $0.id == pendingAnswer.assetID && $0.mediaType == WorkflowTextResponseFile.mediaType }) else {
                throw ProjectStoreError.externalModification
            }
            var attempt = chat.sessions[i].attempts[j]
            guard attempt.output == nil || attempt.output == record.reference else { throw ProjectStoreError.externalModification }
            attempt.output = record.reference
            attempt.status = attempt.settledContentStatus
            attempt.issue = nil
            chat.sessions[i].attempts[j] = attempt
        }
        let selection = try ChatSessionArchiveSelection.make(state: chat, archive: archive, sessionID: sessionID)
        let (assets, packaged, archiveData) = try portableArchive(selection.archive, detached: detached)
        var files = packaged
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Test the next real save, including slash escaping and revision digit growth.
        // Keep an oversized tree outside the live sidecar. It is a rescue copy,
        // never a license to admit a bigger state or silently truncate an answer.
        var portableChat = selection.chat
        portableChat.storageLimitBytes = chat.storageLimitBytes
        let chatData: Data
        do {
            _ = try Self.chatWrite(portableChat, after: portableChat.revision, reserve: 1)
            let compact = try ChatLedger.make(portableChat)
            for (sha, bytes) in compact.additions { inline("ChatHistory/" + sha + ".json", bytes) }
            chatData = compact.bytes
        } catch let issue as WorkflowIssue where issue.code == "project.failure.chatRecordSizeLimit" {
            let session = portableChat.sessions[0]
            inline("Recovery/conversation.json", try encoder.encode(portableChat))
            inline("Recovery/draft.txt", Data(session.draft.utf8))
            for (index, message) in session.messages.enumerated() {
                let body = session.selectedAnswer(messageID: message.id)?.text ?? message.text
                inline("Recovery/messages/\(index)-\(message.id).txt", Data(body.utf8))
            }
            for attempt in session.attempts where !attempt.rawText.isEmpty {
                inline("Recovery/attempts/\(attempt.id).txt", Data(attempt.rawText.utf8))
            }
            portableChat = ChatState()
            portableChat.storageLimitBytes = chat.storageLimitBytes
            let fresh = ChatSession(title: session.title)
            portableChat.sessions = [fresh]
            portableChat.selectedSessionID = fresh.id
            chatData = try encoder.encode(portableChat)
        }
        guard archiveData.count <= ProjectStorageBudget.workflowBytes else {
            throw WorkflowIssue("会话包超出既有存储预算；原会话未改变。", code: "project.failure.sessionPackageStorageBudgetExceeded")
        }
        let pointer = WorkflowSnapshotPointer(generation: UUID(), byteCount: archiveData.count,
            sha256: AssetLocationFiles.hash(archiveData))
        var portable = ProjectManifest(revision: manifest.revision, id: manifest.id,
            name: selection.chat.sessions[0].title, createdAt: manifest.createdAt, assets: assets)
        portable.workflowSnapshot = pointer
        try ProjectFiles.validate(portable)
        func inline(_ path: String, _ bytes: Data) {
            files.append(.init(relativePath: path, sourceURL: nil, data: bytes,
                sha256: AssetLocationFiles.hash(bytes), byteCount: UInt64(bytes.count)))
        }
        inline(pointer.relativePath, archiveData); inline("quick-chat.json", chatData)
        inline(Self.manifestFilename, try ProjectFiles.manifestData(portable))
        let revisions = Set(selection.archive.assets.compactMap { $0.request?.model.revision })
        let dependencies = try ModelCatalog.entries().filter { revisions.contains($0.revision) }
            .map { ProjectBackupModelDependency(catalogID: $0.id, revision: $0.revision, files: $0.files) }
        if detached == nil { try verifyUnchangedManifest() }
        guard try readChatState().bytes == captured.bytes else { throw ProjectStoreError.externalModification }
        var plan = ProjectBackupPlan(projectID: manifest.id, revision: manifest.revision, files: files, modelDependencies: dependencies)
        if detached != nil {
            guard try conflictStamp(chat: captured.bytes) == stamp else { throw ProjectStoreError.externalModification }
            plan.detachedFrom = rootURL
            plan.conflictStamp = stamp
        }
        return plan
    }

    /// Restore into a new independent instance; historical content references retain logical identity.
    public static func restoreBackup(at backup: URL, to destination: URL,
                                     allowIncomplete: Bool = false) async throws -> ProjectBackupReceipt {
        _ = try ProjectFiles.projectURL(destination)
        return try await ProjectBackup.restore(at: backup, to: destination, allowIncomplete: allowIncomplete) { fd in
            for name in ["Tasks", "Audio"] { let directory = try ProjectFiles.openOrCreateDirectory(name, in: fd); Darwin.close(directory) }
            _ = try loadAndMigrate(in: fd, migrationCheckpoint: nil, restoringAs: UUID())
        }
    }

    private func openAssetFile(_ asset: ProjectAsset) throws -> Int32 {
        if asset.fileLocations != nil {
            let url = try assetURL(for: asset)
            let parent = try ProjectFiles.openDirectory(url.deletingLastPathComponent())
            defer { Darwin.close(parent) }
            return try ProjectFiles.openRelativeFile(url.lastPathComponent, in: parent)
        }
        return try ProjectFiles.openRelativeFile(asset.relativePath, in: rootFD)
    }

    /// All readers keep the published digest; a mutable file can never redefine a version.
    private func readAssetData(_ asset: ProjectAsset, limit: Int, cancellable: Bool = false) throws -> Data {
        if cancellable { try Task.checkCancellation() }
        guard let placements = asset.fileLocations else { return try ProjectFiles.read(relative: asset.relativePath, in: rootFD, limit: limit, cancellable: cancellable) }
        try placements.validate()
        guard let location = placements.locations.first(where: { $0.id == placements.preferredLocationID }) else { throw ProjectStoreError.missingAsset }
        let data: Data
        if location.role == .projectCopy {
            data = try ProjectFiles.read(relative: asset.relativePath, in: rootFD, limit: limit, cancellable: cancellable)
        } else {
            data = try AssetLocationFiles.withResolved(location) { try AssetLocationFiles.read($0, maximum: limit).data }
        }
        if cancellable { try Task.checkCancellation() }
        guard data.count == placements.byteCount, AssetLocationFiles.hash(data) == placements.sha256 else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Active file content does not match recorded digest") }
        return data
    }

    public func assetLocationOverview(_ id: UUID, deep: Bool = false) throws -> AssetLocationOverview {
        try checkLocation()
        return try assetLocationOverview(id, deep: deep, archive: workflowState().archive ?? WorkflowArchive())
    }

    private func assetLocationOverview(_ id: UUID, deep: Bool, archive: WorkflowArchive) throws -> AssetLocationOverview {
        try Task.checkCancellation()
        guard let asset = manifest.assets.first(where: { $0.id == id }), let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { throw ProjectStoreError.missingAsset }
        let record = archive.assets.first { $0.reference.assetID == id }
        var uses = [AssetKnownUse]()
        if let reference = record?.reference {
            var historyNodePaths = [String]()
            var historyDisplayPaths = [[AssetKnownUse.PathPart]]()
            func inspect(_ graph: WorkflowGraph, root: WorkflowGraph, tool: WorkflowToolDefinition? = nil,
                         rootNodeID: UUID? = nil, path: [String] = [], displayPath: [AssetKnownUse.PathPart] = [], depth: Int = 0, history: Bool = false) throws {
                try Task.checkCancellation()
                guard depth <= 16 else { throw WorkflowIssue("素材使用位置超过嵌套深度上限。", code: "project.failure.assetUsageNestingLimit") }
                for node in graph.nodes {
                    let nodePath = path + ["流程 \(graph.name) (\(graph.id))", "节点 \(node.title) (\(node.id))"]
                    let visiblePath = displayPath + [.graph(graph.name, graph.id), .node(node.title, node.id)]
                    let targetNodeID = rootNodeID ?? node.id
                    if try WorkflowCheckpointValidation.assetReferences(in: node).contains(reference) {
                        if history {
                            historyNodePaths.append(nodePath.joined(separator: " / "))
                            historyDisplayPaths.append(visiblePath)
                        } else {
                            let owner = tool.map { "tool:\($0.id):\($0.version)" } ?? "graph:\(root.id)"
                            uses.append(.init(id: owner + ":" + nodePath.joined(separator: "/"), kind: .graph,
                                title: tool.map { "工具 · \($0.name) · v\($0.version)" } ?? root.name,
                                detail: (tool == nil ? "当前流程 · " : "工具定义 · ") + nodePath.joined(separator: " / "),
                                graphID: tool == nil ? root.id : nil, nodeID: tool == nil ? targetNodeID : nil, assetID: nil,
                                displayName: tool?.name ?? root.name, path: visiblePath, toolVersion: tool?.version,
                                referenceID: owner))
                        }
                    }
                    func nested(_ body: WorkflowGraph, _ label: String, _ part: AssetKnownUse.PathPart) throws {
                        try inspect(body, root: root, tool: tool, rootNodeID: targetNodeID,
                            path: nodePath + [label], displayPath: visiblePath + [part], depth: depth + 1, history: history)
                    }
                    switch node.control {
                    case .branch(_, let then, let otherwise):
                        try nested(then, "Branch then", .branchTrue); try nested(otherwise, "Branch otherwise", .branchFalse)
                    case .map(let body, _): try nested(body, "Map body", .mapBody)
                    case .loop(let body, _, _, _): try nested(body, "Loop body", .loopBody)
                    case .invoke, nil: break
                    }
                }
            }
            for graph in archive.graphs { try inspect(graph, root: graph) }
            for tool in archive.tools ?? [] { try inspect(tool.graph, root: tool.graph, tool: tool) }
            for derived in archive.assets where derived.parents.contains(reference) {
                let child = derived.reference.assetID
                let childAsset = manifest.assets.first(where: { $0.id == child })
                uses.append(.init(id: "asset:\(child)", kind: .derivedAsset,
                    title: childAsset?.name ?? child.uuidString,
                    detail: "派生素材 · \(derived.operationID)", graphID: nil, nodeID: nil,
                    assetID: childAsset.flatMap { WorkflowMediaFormat.descriptor($0.mediaType) == nil ? nil : child },
                    displayName: childAsset?.name, operationID: derived.operationID))
            }
            for run in archive.runs {
                if try WorkflowCheckpointValidation.assetReferences(in: run).contains(reference) {
                    historyNodePaths.removeAll(keepingCapacity: true)
                    historyDisplayPaths.removeAll(keepingCapacity: true)
                    try inspect(run.graph, root: run.graph, history: true)
                    let location = historyNodePaths.first ?? "步骤或恢复点记录"
                    let additional = historyNodePaths.count > 1 ? " · 另 \(historyNodePaths.count - 1) 个节点" : ""
                    uses.append(.init(id: "run:\(run.id)", kind: .run,
                        title: "运行 \(run.id.uuidString)",
                        detail: "历史流程 · \(run.graph.name) (\(run.graph.id)) · \(location)\(additional) · 运行证据 · \(run.createdAt.formatted())",
                        graphID: nil, nodeID: nil, assetID: nil, displayName: run.graph.name,
                        path: historyDisplayPaths.first ?? [.graph(run.graph.name, run.graph.id)],
                        createdAt: run.createdAt, additionalNodeCount: max(0, historyNodePaths.count - 1)))
                }
            }
        }
        guard let placements = asset.fileLocations else {
            let location = AssetFileLocation(id: id, libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy,
                url: rootURL.appendingPathComponent(asset.relativePath), registeredAt: asset.createdAt)
            let digest = record?.reference.sha256 ?? asset.metadata.imageContentSHA256
                ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256
                ?? asset.metadata.pitch?.contentSHA256
            let status: AssetLocationStatus
            var reason: String?
            var issue: AssetFileIssue?
            var diagnostic: WorkflowIssue?
            do {
                let fd = try ProjectFiles.openRelativeFile(asset.relativePath, in: rootFD)
                defer { Darwin.close(fd) }
                var file = stat()
                guard fstat(fd, &file) == 0 else { throw ProjectFiles.error() }
                if deep, let digest {
                    let read = try AssetLocationFiles.read(rootURL.appendingPathComponent(asset.relativePath), maximum: format.maximumBytes)
                    guard AssetLocationFiles.hash(read.data) == digest else { throw ProjectStoreError.externalModification }
                }
                try Task.checkCancellation()
                status = deep && digest != nil ? .verified : .pendingVerification
                reason = digest == nil ? "No recorded content digest" : (deep ? nil : "Content not explicitly verified")
                issue = digest == nil ? .missingDigest : (deep ? nil : .unverified)
            } catch is CancellationError { throw CancellationError() }
            catch ProjectStoreError.externalModification { status = .changed; reason = "Content digest differs"; issue = .contentMismatch }
            catch ProjectStoreError.unsafePath { status = .corrupt; reason = "Not a safe regular file"; issue = .unsafeFile }
            catch {
                // Keep typed failure metadata; never infer file state from diagnostic prose.
                status = .pendingVerification; reason = error.localizedDescription; issue = .checkFailed
                diagnostic = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: "files.issue.checkFailed", arguments: WorkflowIssue.causeArguments(for: error))
            }
            return .init(asset: asset, contentSHA256: digest, byteCount: nil,
                         locations: [.init(location: location, status: status, reason: reason, resolvedURL: location.url, issue: issue, diagnosticCode: diagnostic?.code, diagnosticArguments: diagnostic?.arguments ?? [:])], selectedLocationID: id,
                         knownUseCount: uses.count, knownUses: uses)
        }
        var states = [AssetLocationInspection]()
        for location in placements.locations {
            try Task.checkCancellation()
            if location.role != .projectCopy {
                states.append(AssetLocationFiles.inspect(location, expected: placements,
                    deep: deep, maximum: format.maximumBytes))
                continue
            }
            do {
                let fd = try ProjectFiles.openRelativeFile(asset.relativePath, in: rootFD); defer { Darwin.close(fd) }
                var file = stat(); guard fstat(fd, &file) == 0 else { throw ProjectFiles.error() }
                if deep {
                    let read = try AssetLocationFiles.read(rootURL.appendingPathComponent(asset.relativePath), maximum: format.maximumBytes)
                    guard UInt64(read.data.count) == placements.byteCount,
                          AssetLocationFiles.hash(read.data) == placements.sha256 else { throw ProjectStoreError.externalModification }
                }
                let verified = location.lastVerifiedAt != nil && location.fingerprint == AssetFileFingerprint(file)
                let contentChecked = deep
                states.append(.init(location: location, status: contentChecked || verified ? .verified : .pendingVerification,
                    reason: contentChecked || verified ? nil : "文件身份变化或尚未显式核对内容。", resolvedURL: rootURL.appendingPathComponent(asset.relativePath), issue: contentChecked || verified ? nil : .metadataChanged))
            } catch { states.append(.init(location: location, status: error as? ProjectStoreError == .externalModification ? .changed : .pendingVerification, reason: error.localizedDescription, resolvedURL: nil, issue: error as? ProjectStoreError == .externalModification ? .contentMismatch : AssetFileOperationFailure.classify(error), diagnosticCode: WorkflowIssue.presentation(for: error)?.code, diagnosticArguments: WorkflowIssue.causeArguments(for: error))) }
        }
        try Task.checkCancellation()
        return .init(asset: asset, contentSHA256: placements.sha256, byteCount: placements.byteCount,
                     locations: states, selectedLocationID: placements.preferredLocationID,
                     knownUseCount: uses.count, knownUses: uses)
    }

    public func projectFileOverview(deep: Bool = false) throws -> ProjectFileOverview {
        try checkLocation()
        // The project-wide projection never hashes media; explicit verification names one asset.
        _ = deep
        let archive = try workflowState().archive ?? WorkflowArchive()
        let values = try manifest.assets.filter { WorkflowMediaFormat.descriptor($0.mediaType) != nil }.map { try assetLocationOverview($0.id, deep: false, archive: archive) }
        let external = values.filter { item in item.asset.fileLocations?.locations.first(where: { $0.id == item.selectedLocationID })?.role != .projectCopy && item.asset.fileLocations != nil }
        let bytes = try external.reduce(UInt64(0)) { total, item in
            let sum = total.addingReportingOverflow(item.byteCount ?? 0)
            guard !sum.overflow else { throw ProjectStoreError.invalidProject("收纳大小溢出。", presentationCode: "project.failure.collectionSizeOverflow") }; return sum.partialValue
        }
        var libraries: [UUID: (String, Int, Int, Int)] = [:]
        for item in values { for location in item.locations {
            let key = location.location.libraryID
            var row = libraries[key] ?? (location.location.libraryName, 0, 0, 0)
            if location.status == .offline { row.1 += 1 }
            if location.status == .needsAuthorization { row.2 += 1 }
            if location.status == .missing { row.3 += 1 }
            libraries[key] = row
        } }
        let availability = libraries.map { AssetLibraryAvailability(libraryID: $0.key, name: $0.value.0,
            offline: $0.value.1, needsAuthorization: $0.value.2, missing: $0.value.3) }.sorted { $0.name < $1.name }
        return .init(projectID: manifest.id, revision: manifest.revision, assets: values,
            bytesToCollect: bytes, externalCount: external.count, libraryAvailability: availability)
    }

    /// Explicitly checks one registered placement and persists proof only for this unchanged snapshot.
    public func verifyAssetLocation(_ id: UUID, locationID: UUID? = nil) throws {
        try checkLocation(); try Task.checkCancellation()
        let projectID = manifest.id, instanceID = manifest.effectiveInstanceID, revision = manifest.revision
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }),
              let format = WorkflowMediaFormat.descriptor(manifest.assets[index].mediaType) else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        let archive = try workflowState().archive
        let knownDigest = asset.fileLocations?.sha256
            ?? archive?.assets.first(where: { $0.reference.assetID == id })?.reference.sha256
            ?? asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256
            ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256
        guard let knownDigest else { throw AssetFileOperationFailure(.missingDigest, diagnostic: "No recorded content digest") }
        let placements = asset.fileLocations
        let chosenID = locationID ?? placements?.preferredLocationID ?? id
        guard let location = placements?.locations.first(where: { $0.id == chosenID })
            ?? (placements == nil && chosenID == id ? AssetFileLocation(id: id, libraryID: manifest.id,
                libraryName: manifest.name, role: .projectCopy) : nil) else {
            throw ProjectStoreError.missingAsset
        }
        let url = location.role == .projectCopy ? rootURL.appendingPathComponent(asset.relativePath) : nil
        let read: AssetLocationFiles.Read
        if let url { read = try AssetLocationFiles.read(url, maximum: format.maximumBytes) }
        else { read = try AssetLocationFiles.withResolved(location) { try AssetLocationFiles.read($0, maximum: format.maximumBytes) } }
        guard UInt64(read.data.count) == (placements?.byteCount ?? UInt64(read.data.count)),
              AssetLocationFiles.hash(read.data) == knownDigest else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Selected file digest does not match") }
        try Task.checkCancellation()
        let currentFingerprint: AssetFileFingerprint
        if let url { currentFingerprint = try AssetLocationFiles.fingerprint(url) }
        else { currentFingerprint = try AssetLocationFiles.withResolved(location) { try AssetLocationFiles.fingerprint($0) } }
        guard currentFingerprint == read.fingerprint else { throw ProjectStoreError.externalModification }
        try checkLocation(); try verifyUnchangedManifest()
        guard manifest.id == projectID, manifest.effectiveInstanceID == instanceID,
              manifest.revision == revision, manifest.assets[index] == asset else {
            throw ProjectStoreError.externalModification
        }
        var updated = location
        updated.fingerprint = read.fingerprint
        updated.lastVerifiedAt = Date()
        var replacement = placements ?? AssetFileLocations(sha256: knownDigest, byteCount: UInt64(read.data.count),
            preferredLocationID: id, locations: [location])
        guard let placementIndex = replacement.locations.firstIndex(where: { $0.id == chosenID }) else { throw ProjectStoreError.missingAsset }
        replacement.locations[placementIndex] = updated
        try replacement.validate()
        var candidate = manifest; candidate.assets[index].fileLocations = replacement
        try Task.checkCancellation()
        try commit(candidate)
    }

    /// Register a user-selected same-content location. Identity/version/source record stay unchanged.
    public func relocateAsset(_ id: UUID, to source: URL) throws {
        try checkLocation()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }), let format = WorkflowMediaFormat.descriptor(manifest.assets[index].mediaType) else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        let archive = try workflowState().archive
        guard let expected = asset.fileLocations?.sha256 ?? archive?.assets.first(where: { $0.reference.assetID == id })?.reference.sha256
            ?? asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256 else {
            throw AssetFileOperationFailure(.missingDigest, diagnostic: "No recorded content digest for relink")
        }
        let read = try AssetLocationFiles.read(source, maximum: format.maximumBytes)
        guard AssetLocationFiles.hash(read.data) == expected else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Relink content digest does not match") }
        let location = try AssetLocationFiles.register(source, read: read, role: .externalOriginal)
        var placements = asset.fileLocations ?? .init(sha256: expected, byteCount: UInt64(read.data.count), preferredLocationID: id,
            locations: [.init(id: id, libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy)])
        // A second alias/bookmark of the same physical file is not another copy.
        if let i = placements.locations.firstIndex(where: { $0.fingerprint?.device == location.fingerprint?.device && $0.fingerprint?.inode == location.fingerprint?.inode }) {
            let original = placements.locations[i]
            var refreshed = location
            refreshed.id = original.id
            // A package copy moved out of its recorded relative path is now an
            // externally authorized file, even when its inode is unchanged.
            refreshed.role = original.role == .projectCopy &&
                source.standardizedFileURL != rootURL.appendingPathComponent(asset.relativePath).standardizedFileURL
                ? .externalOriginal : original.role
            refreshed.registeredAt = original.registeredAt
            refreshed.contentCreatedAt = original.contentCreatedAt ?? location.contentCreatedAt
            placements.locations[i] = refreshed
            placements.preferredLocationID = refreshed.id
        } else { placements.locations.append(location); placements.preferredLocationID = location.id }
        try placements.validate()
        var candidate = manifest; candidate.assets[index].fileLocations = placements
        try commit(candidate)
    }

    /// Matches only known filenames immediately inside the explicitly chosen folder, then hashes.
    public func relocateAssets(in folder: URL) throws -> [AssetRelocationResult] {
        try checkLocation()
        let fd = try ProjectFiles.openDirectory(folder); defer { Darwin.close(fd) }
        let assets = manifest.assets.filter { $0.fileLocations != nil }
        var results = [AssetRelocationResult]()
        for asset in assets {
            if Task.isCancelled {
                results.append(.init(id: asset.id, matched: false, message: "Not processed after cancellation", outcome: .notProcessed, assetName: asset.name, sourcePath: asset.fileLocations?.locations.first?.url?.path)); continue
            }
            guard let placements = asset.fileLocations else { continue }
            let names = Set(placements.locations.compactMap { $0.url?.lastPathComponent })
            var matches = [URL](), failures = [Error]()
            var cancelled = false
            for name in names.sorted() {
                let url = folder.appendingPathComponent(name)
                var info = stat()
                let found = lstat(url.path, &info), code = errno
                if found != 0, code == ENOENT { continue }
                do {
                    try Task.checkCancellation()
                    if found != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
                    guard let format = WorkflowMediaFormat.descriptor(asset.mediaType) else { continue }
                    let bytes = try AssetLocationFiles.read(url, maximum: format.maximumBytes)
                    if AssetLocationFiles.hash(bytes.data) == placements.sha256 { matches.append(url) }
                } catch is CancellationError { cancelled = true; break }
                catch { failures.append(error) }
            }
            let source = placements.locations.first(where: { $0.id == placements.preferredLocationID })?.url?.path
            if cancelled {
                results.append(.init(id: asset.id, matched: false, message: "Cancelled while locating", outcome: .cancelled, assetName: asset.name, sourcePath: source)); continue
            }
            guard matches.count == 1 else {
                let error = failures.first
                let failure = error.map { AssetFileOperationFailure(AssetFileOperationFailure.classify($0), diagnostic: String(reflecting: $0) + "\n" + $0.localizedDescription, cause: $0) }
                results.append(.init(id: asset.id, matched: false, message: error?.localizedDescription ?? (matches.isEmpty ? "No matching file" : "Multiple matching files"),
                    outcome: matches.isEmpty && error != nil ? .failed : (matches.isEmpty ? .noMatch : .ambiguous), assetName: asset.name, sourcePath: source, failure: failure)); continue
            }
            do {
                try Task.checkCancellation()
                try relocateAsset(asset.id, to: matches[0])
                results.append(.init(id: asset.id, matched: true, message: "Relinked", outcome: .relocated, assetName: asset.name, sourcePath: source))
            } catch {
                results.append(.init(id: asset.id, matched: false, message: error.localizedDescription, outcome: error is CancellationError ? .cancelled : .failed,
                    assetName: asset.name, sourcePath: source, failure: .init(AssetFileOperationFailure.classify(error), diagnostic: String(reflecting: error) + "\n" + error.localizedDescription, cause: error)))
            }
        }
        return results
    }

    public func useAssetLocation(_ id: UUID, locationID: UUID) throws {
        try checkLocation()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }), var placements = manifest.assets[index].fileLocations,
              placements.locations.contains(where: { $0.id == locationID }) else { throw ProjectStoreError.missingAsset }
        try verifyAssetLocation(id, locationID: locationID)
        placements = manifest.assets[index].fileLocations ?? placements
        placements.preferredLocationID = locationID
        var candidate = manifest; candidate.assets[index].fileLocations = placements; try commit(candidate)
    }

    /// One file transaction, not a move. The old location is retained until the new bytes and manifest publish.
    public func collectAsset(_ id: UUID, to libraryFolder: URL? = nil) throws {
        try collectAsset(id, to: libraryFolder, checkpoint: { _ in })
    }
    func collectAsset(_ id: UUID, to libraryFolder: URL?, checkpoint: @escaping (AssetCopyCheckpoint) throws -> Void) throws {
        var published: URL?
        var stage: AssetFileOperationFailure.Stage = .notPublished
        do {
        try checkLocation(); try Task.checkCancellation()
        guard let index = manifest.assets.firstIndex(where: { $0.id == id }), let format = WorkflowMediaFormat.descriptor(manifest.assets[index].mediaType) else { throw ProjectStoreError.missingAsset }
        let asset = manifest.assets[index]
        let data = try readAssetData(asset, limit: format.maximumBytes)
        let digest = AssetLocationFiles.hash(data)
        // Inspect provenance without publishing a workflow revision as a side effect.
        let archive = try workflowState().archive
        let expected = asset.fileLocations?.sha256 ?? archive?.assets.first(where: { $0.reference.assetID == id })?.reference.sha256
            ?? asset.metadata.imageContentSHA256 ?? asset.metadata.audio?.contentSHA256 ?? asset.metadata.video?.contentSHA256 ?? asset.metadata.pitch?.contentSHA256
        if let expected, digest != expected { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Copy source content does not match recorded digest") }
        if libraryFolder == nil, asset.fileLocations == nil { return } // Already stored in this project.
        var placements = asset.fileLocations ?? .init(sha256: digest, byteCount: UInt64(data.count), preferredLocationID: id,
            locations: [.init(id: id, libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy)])
        let location: AssetFileLocation
        if let libraryFolder {
            let fd = try ProjectFiles.openDirectory(libraryFolder); defer { Darwin.close(fd) }
            var vfs = statvfs(); guard fstatvfs(fd, &vfs) == 0 else { throw ProjectFiles.error() }
            let available = UInt64(vfs.f_bavail).multipliedReportingOverflow(by: UInt64(vfs.f_frsize))
            guard !available.overflow, available.partialValue >= UInt64(data.count) else { throw AssetFileOperationFailure(.insufficientSpace, diagnostic: "Insufficient destination capacity before copy") }
            let name = "D-" + id.uuidString + "-" + UUID().uuidString + "." + format.suffix
            try ProjectFiles.publish(in: fd, name: name, replacing: false, afterRename: {
                let url = libraryFolder.appendingPathComponent(name)
                published = url; stage = .writtenSync
                try checkpoint(.published(url))
            }) { out in
                try data.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count { try Task.checkCancellation(); let count = min(1024 * 1024, bytes.count - offset); try ProjectFiles.writeAll(UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + count)]), to: out); offset += count }
                }
            }
            let copied = libraryFolder.appendingPathComponent(name)
            stage = .writtenVerification
            let frozen = try AssetLocationFiles.read(copied, maximum: data.count)
            guard frozen.data == data else { throw ProjectStoreError.externalModification }
            location = try AssetLocationFiles.register(copied, read: frozen, role: .independentCopy)
            try checkpoint(.verified(copied))
        } else {
            if asset.relativePath.hasPrefix("WorkflowAssets/") {
                _ = try stageWorkflowMedia(data, assetID: id, suffix: format.suffix, limit: format.maximumBytes)
            } else {
                // Existing Tasks/Audio originals remain at their declared path; never overwrite them.
                guard try ProjectFiles.read(relative: asset.relativePath, in: rootFD, limit: format.maximumBytes) == data else { throw ProjectStoreError.externalModification }
            }
            let copiedURL = rootURL.appendingPathComponent(asset.relativePath)
            let created = try? copiedURL.resourceValues(forKeys: [.creationDateKey]).creationDate
            var projectCopy = placements.locations.first(where: { $0.role == .projectCopy })
                ?? .init(libraryID: manifest.id, libraryName: manifest.name, role: .projectCopy,
                    contentCreatedAt: created)
            projectCopy.fingerprint = try AssetLocationFiles.fingerprint(copiedURL)
            projectCopy.lastVerifiedAt = Date()
            location = projectCopy
        }
        try Task.checkCancellation()
        // Recheck a mutable original before updating which location owns future reads.
        guard try readAssetData(asset, limit: format.maximumBytes) == data else { throw AssetFileOperationFailure(.contentMismatch, diagnostic: "Copy source changed before location commit") }
        if let existing = placements.locations.firstIndex(where: { $0.id == location.id }) {
            placements.locations[existing] = location
        } else { placements.locations.append(location) }
        placements.preferredLocationID = location.id; try placements.validate()
        var candidate = manifest; candidate.assets[index].fileLocations = placements
        if let published { stage = .writtenCommit; try checkpoint(.beforeCommit(published)) }
        try commit(candidate)
        } catch {
            if let published {
                throw AssetFileOperationFailure(AssetFileOperationFailure.classify(error), stage: stage,
                    destination: published, diagnostic: String(reflecting: error) + "\n" + error.localizedDescription, cause: error)
            }
            throw error
        }
    }

    public func collectProjectMedia() throws -> [AssetRelocationResult] {
        try collectProjectMedia(afterItem: { _ in })
    }
    func collectProjectMedia(afterItem: (AssetRelocationResult) -> Void) throws -> [AssetRelocationResult] {
        let snapshot = try projectFileOverview()
        var results = [AssetRelocationResult]()
        for item in snapshot.assets where item.asset.fileLocations != nil {
            let source = item.locations.first(where: { $0.id == item.selectedLocationID })?.resolvedURL?.path
            if Task.isCancelled {
                results.append(.init(id: item.asset.id, matched: false, message: "Not processed after cancellation", outcome: .notProcessed, assetName: item.asset.name, sourcePath: source)); continue
            }
            do {
                try collectAsset(item.asset.id)
                results.append(.init(id: item.asset.id, matched: true, message: "Copied into project", outcome: .collected, assetName: item.asset.name, sourcePath: source))
            } catch {
                results.append(.init(id: item.asset.id, matched: false, message: error.localizedDescription,
                    outcome: error is CancellationError ? .cancelled : .failed, assetName: item.asset.name, sourcePath: source,
                    failure: error as? AssetFileOperationFailure ?? .init(AssetFileOperationFailure.classify(error), diagnostic: String(reflecting: error) + "\n" + error.localizedDescription, cause: error)))
            }
            if let result = results.last { afterItem(result) }
        }
        return results
    }
}
