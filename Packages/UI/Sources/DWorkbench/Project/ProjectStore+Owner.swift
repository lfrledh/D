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
    private(set) var isTemporaryChatStorage = false
    public func excludeFromBackupsForTemporaryChat() throws {
        guard manifest.assets.isEmpty, manifest.jobs.isEmpty, try readChatState().bytes == nil else { throw ProjectStoreError.invalidTransition }
        isTemporaryChatStorage = true
    }
    public static let manifestFilename = "project.json"
    private let rootFD: Int32
    private let lockFD: Int32
    private(set) var manifest: ProjectManifest
    let creationNames: ProjectCreationNames
    private var completionNames: [UUID: ProjectCreationNames] = [:]
    private var isClosed = false
    private let emptyWorkflowRevision = UUID()
    private(set) var captureDirectories: [UUID: Int32] = [:]
    private(set) var preparedImageReferences: [UUID: (assetID: UUID, reference: ImageReference)] = [:]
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
    private(set) var chatValidatedBytes: Data?
    private(set) var chatLedger: ChatLedger?
    private(set) var chatWriteBaselineInitialized = false
    private var chatPendingLedger: ChatLedger?
    var chatPendingBytes: Data? { chatPendingLedger?.bytes }
    private var chatPendingBaseRevision: UInt64?
    private(set) var pendingManifest: (bytes: Data, value: ProjectManifest)?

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

    public func snapshot() -> ProjectManifest { manifest }

    private(set) var invalidatedPitchRuns: Set<UUID> = []
    private(set) var preparedPitchInputs: [UUID: PitchAnalysisRequest] = [:]

    // The lock and the lifetime of the root descriptor stay here. The borrowed
    // descriptor is actor-isolated and must never be closed by an operation.
    var borrowedRootDescriptor: Int32 { isClosed ? -1 : rootFD }

    func beginCompletion(_ id: UUID, names: ProjectCreationNames?) -> ProjectCreationNames {
        let resolved = completionNames[id] ?? names ?? creationNames
        completionNames[id] = resolved
        return resolved
    }
    func endCompletion(_ id: UUID) { completionNames.removeValue(forKey: id) }
    func rememberImage(_ id: UUID, assetID: UUID, reference: ImageReference) {
        preparedImageReferences[id] = (assetID, reference)
    }
    func forgetImage(_ id: UUID) { preparedImageReferences.removeValue(forKey: id) }
    func rememberPitch(_ id: UUID, _ request: PitchAnalysisRequest) { preparedPitchInputs[id] = request }
    func invalidatePitch(_ id: UUID) { invalidatedPitchRuns.insert(id) }
    func rememberCapture(_ id: UUID, _ descriptor: Int32) { captureDirectories[id] = descriptor }
    func closeCaptureDescriptor(_ id: UUID) {
        if let directory = captureDirectories.removeValue(forKey: id) { Darwin.close(directory) }
    }

    func documentIndex(_ id: UUID) throws -> Int {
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

    public func flush() throws {
        try checkLocation()
        // Each mutation is already durable. Verify the manifest still exists; a disconnected
        // volume must not be mistaken for a successful close merely because state is in memory.
        try verifyUnchangedManifest()
        guard fsync(rootFD) == 0 else { throw ProjectFiles.error() }
    }

    @discardableResult
    func verifyUnchangedManifest() throws -> Data {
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
                guard actual.hasSameEditableRepresentation(as: saved) else {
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

    func recover(markInterrupted: Bool, names: ProjectCreationNames) async throws -> ProjectManifest {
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
            if candidate.jobs[index].request.input.pitchSource != nil { continue }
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
                candidate.jobs[index].errorArguments = DIssue.causeArguments(for: error)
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

    func readPNG(relative: String, job: ProjectJob) throws -> MediaMetadata {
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
        if case .image(let request) = try job.request.documentInput() {
            guard width == request.width, height == request.height else { throw ProjectStoreError.invalidImage(relative) }
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == width, image.height == height else { throw ProjectStoreError.invalidImage(relative) }
        return MediaMetadata(width: width, height: height,
                             bitDepth: properties[kCGImagePropertyDepth as String] as? Int,
                             colorSpace: properties[kCGImagePropertyProfileName as String] as? String)
    }

    func checkLocation() throws {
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
    func commit(_ value: ProjectManifest, beforeWrite: (() throws -> Void)? = nil,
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
// Workflow records extend the existing project owner. There is no second database or project lock.
extension ProjectStore {

    public func workflowState() throws -> WorkflowStoredState {
        try checkLocation(); try verifyUnchangedManifest()
        return try readWorkflowState(for: manifest)
    }

    func readWorkflowState(for manifest: ProjectManifest) throws -> WorkflowStoredState {
        guard let pointer = manifest.workflowSnapshot else { return .init(archive: WorkflowArchive(revision: emptyWorkflowRevision)) }
        guard pointer.byteCount > 0, pointer.byteCount <= ProjectStorageBudget.workflowBytes,
              PitchSourceIdentity.isDigest(pointer.sha256) else { throw DIssue(code: "project.failure.workflowSnapshotIndexInvalid") }
        let diskBytes = try ProjectFiles.read(relative: pointer.relativePath, in: rootFD, limit: pointer.byteCount)
        guard diskBytes.count == pointer.byteCount, DChecksum.sha256(diskBytes) == pointer.sha256 else {
            throw DIssue(code: "project.failure.workflowSnapshotDigestMismatch")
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
        guard let header = try? decoder.decode(Header.self, from: data) else { throw DIssue(code: "project.failure.workflowSnapshotCorrupt") }
        guard WorkflowArchive.supportedVersions.contains(header.version) else {
            return .init(archive: nil, readOnlyReason: "流程格式 v\(header.version) 尚不支持；原始数据与连接已保留，只读。", originalBytes: data, readOnlyCode: "workflow.readOnly.version", readOnlyArguments: ["version": String(header.version)])
        }
        if let identity = try WorkflowArchiveInspection.unknownOperation(in: data) {
            return .init(archive: nil, readOnlyReason: "未知操作或版本：\(identity)。保留整份原始流程，只读。", originalBytes: data, readOnlyCode: "workflow.readOnly.operation", readOnlyArguments: ["identity": identity])
        }
        var archive: WorkflowArchive
        do { archive = try decoder.decode(WorkflowArchive.self, from: data) }
        catch { throw DIssue(code: "project.failure.workflowDataDecodeFailed") }
        // Unknown properties must never disappear through Codable's default key ignoring.
        if try WorkflowArchiveInspection.containsUnknownFields(original: data, decoded: archive) {
            return .init(archive: nil, readOnlyReason: "流程包含未识别字段，原件完整保留，只读。", originalBytes: data, readOnlyCode: "workflow.readOnly.fields", readOnlyArguments: [:])
        }
        try archive.unpackTextHistory()
        try validateWorkflowArchive(archive, assets: manifest.assets)
        validatedWorkflowRead = .init(pointer: pointer, history: history, diskBytes: diskBytes, bytes: data, assets: manifest.assets, archive: archive)
        return .init(archive: archive)
    }

    /// Draft configuration and execution history are saved together; Store retains all published asset records.
    public func saveWorkflow(graphs: [WorkflowGraph], runs: [WorkflowRun], expectedRevision: UUID, tools: [WorkflowToolDefinition]? = nil, batchStages: [WorkflowBatchStage]? = nil, containerSubmissions: [WorkflowContainerSubmission]? = nil, collectionRequests: [WorkflowAssetCollectionRequest]? = nil) throws -> WorkflowArchive {
        var archive = try workflowCandidate(graphs: graphs, runs: runs, expectedRevision: expectedRevision,
            tools: tools, batchStages: batchStages, containerSubmissions: containerSubmissions, collectionRequests: collectionRequests)
        // workflowCandidate has already verified the manifest, the expected
        // revision and the snapshot on disk. Compare actual encoded bytes too:
        // Swift String equality alone would lose Unicode normalization edits.
        if let current = validatedWorkflowRead, current.pointer == manifest.workflowSnapshot,
           current.archive == archive {
            let bytes = try Self.workflowBytes(archive)
            // Old writers serialized Set members in arbitrary order. Compare
            // both decoded values with this encoder if disk bytes differ.
            if try bytes == current.bytes || bytes == Self.workflowBytes(current.archive) {
                return current.archive
            }
        }
        archive.revision = UUID()
        try commitWorkflow(archive, assets: manifest.assets)
        return archive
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
        return cache.appendingPathComponent(DChecksum.sha256(Data(binding.utf8)) + ".json")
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
    func plainSnapshot(_ descriptor: Int32) -> Bool {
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
            return DChecksum.sha256(bytes) == pointer.sha256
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

    func workflowHistoryInputs(_ bytes: Data) throws -> [ProjectBackupInput] {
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
            guard DChecksum.sha256(raw) == pointer.sha256 else { throw ProjectStoreError.externalModification }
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
                  DFileIO.publish(dir, file, stage, file) else { return count }
            do {
                let fd = try ProjectFiles.openRelativeFile(file, in: stage)
                defer { Darwin.close(fd) }
                guard fstat(fd, &info) == 0, info.st_dev == item.identity.device, info.st_ino == item.identity.inode,
                      plainSnapshot(fd),
                      try DChecksum.sha256(ProjectFiles.read(relative: file, in: stage, limit: item.pointer.byteCount)) == item.pointer.sha256 else {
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
                guard DFileIO.publish(stage, file, dir, file),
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

    func commitWorkflow(_ archive: WorkflowArchive, assets: [ProjectAsset],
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
        let pointer = WorkflowSnapshotPointer(generation: UUID(), byteCount: data.count, sha256: DChecksum.sha256(data))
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
                      DChecksum.sha256(try readAssetData(asset, limit: format.maximumBytes)) == reference.sha256 else {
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
}

extension ProjectStore {
    func readChatState() throws -> (state: ChatState, bytes: Data?) {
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
    func recoveringForkEvidence(_ state: ChatState) -> ChatState {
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
        guard DFileIO.publish(rootFD, "quick-chat.json", rootFD, saved) else {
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
            throw DIssue(code: "chat.error.chatRevisionLimit")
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
    func readQuickCreationState() throws -> (state: QuickCreationState, bytes: Data?) {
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
            throw DIssue(code: "project.failure.quickRecordUnsafeExtensionsOrValues")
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
            throw DIssue("Quick recovery exceeds the archive limit.", code: "project.failure.quickRecordSizeLimit")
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
}
