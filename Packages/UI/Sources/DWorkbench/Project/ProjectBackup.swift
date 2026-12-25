import CryptoKit
import Darwin
import Foundation

public struct ProjectBackupInput: Sendable {
    public let relativePath: String
    public let sourceURL: URL?
    public let data: Data?
    public let sha256: String
    public let byteCount: UInt64
    // Resolved only for the duration of the verified transfer, never serialized.
    var scopedSource: AssetFileLocation?
    public init(relativePath: String, sourceURL: URL?, data: Data?, sha256: String, byteCount: UInt64) {
        self.relativePath = relativePath; self.sourceURL = sourceURL; self.data = data
        self.sha256 = sha256; self.byteCount = byteCount
    }
}

public struct ProjectBackupModelDependency: Sendable {
    public let catalogID: String
    public let revision: String
    public let files: [ModelFile]
    public let relativeRoot: String?
    public init(catalogID: String, revision: String, files: [ModelFile], relativeRoot: String? = nil) {
        self.catalogID = catalogID; self.revision = revision; self.files = files; self.relativeRoot = relativeRoot
    }
}

/// A verified restore output, never the project that initiated restoration.
public struct ProjectRestoredModel: Sendable, Identifiable {
    public let id: String
    public let catalogID: String
    public let revision: String
    public let directory: URL?
    public let diagnostic: String?
    public var diagnosticCode: String? = nil
}


public struct ProjectBackupPlan: Sendable {
    public let projectID: UUID
    public let revision: UInt64
    public let files: [ProjectBackupInput]
    var detachedFrom: URL?
    // In-memory confirmation only. Never copied to the portable archive.
    struct ConflictStamp: Sendable, Equatable {
        let manifest: String
        let chat: String?
    }
    var conflictStamp: ConflictStamp?
    public let modelDependencies: [ProjectBackupModelDependency]
    public let missing: [String]
    public init(projectID: UUID, revision: UInt64, files: [ProjectBackupInput],
                modelDependencies: [ProjectBackupModelDependency] = [], missing: [String] = []) {
        self.projectID = projectID; self.revision = revision; self.files = files
        self.modelDependencies = modelDependencies; self.missing = missing
    }
}

public struct ProjectBackupReceipt: Sendable {
    public let id: UUID
    public let directory: URL
    public let complete: Bool
    public let fileCount: Int
    public let byteCount: UInt64
    public let missing: [String]
    public let restoredModels: [ProjectRestoredModel]
    public init(id: UUID, directory: URL, complete: Bool, fileCount: Int, byteCount: UInt64, missing: [String], restoredModels: [ProjectRestoredModel] = []) {
        self.id = id; self.directory = directory; self.complete = complete
        self.fileCount = fileCount; self.byteCount = byteCount; self.missing = missing; self.restoredModels = restoredModels
    }
}

public enum ProjectBackupError: LocalizedError, Sendable {
    public struct POSIXFailure: Sendable {
        public let operation: String
        public let code: Int32
        public let published: Bool
        public let existingBackup: Bool
    }
    public struct FoundationFailure: Sendable {
        public let operation: String
        public let domain: String
        public let code: Int
        public let underlyingDomain: String?
        public let underlyingCode: Int?
    }

    case unsafePath(String)
    case alreadyExists(String)
    case invalidPackage(String)
    case incompleteRequiresConfirmation([String])
    case integrity(String)
    case publishedIntegrity(String)
    case insufficientSpace
    case io(String)
    case posix(POSIXFailure)
    case foundation(FoundationFailure)

    public var errorDescription: String? {
        switch self {
        case .unsafePath: return "备份位置或文件路径不安全。请重新选择有效位置。"
        case .alreadyExists: return "目标位置已有文件。请选择其他名称，现有文件未被覆盖。"
        case .incompleteRequiresConfirmation: return "Incomplete backup requires explicit confirmation."
        case .invalidPackage: return "备份包无效或不完整。请检查备份来源。"
        case .integrity: return "备份文件核对失败。请检查原文件或备份包。"
        case .publishedIntegrity: return "已发布的结果核对失败；本操作未删除结果，请检查所选位置，勿直接重试。"
        case .insufficientSpace: return "目标磁盘空间不足。请释放空间后重试。"
        case .io(let detail): return "备份或恢复失败：\(detail)"
        case .posix(let failure):
            let state = failure.existingBackup
                ? "核验未删除所选备份，请检查备份包和所在磁盘。"
                : failure.published
                    ? "结果已发布，本操作未删除结果；请先检查所选位置，勿直接重试。"
                    : "结果未发布，现有文件未被覆盖。"
            let action: String
            switch failure.code {
            case EACCES, EPERM: action = "请检查所选位置的访问权限。"
            case ENOSPC: action = "请释放目标磁盘空间。"
            case ENOENT: action = "请确认所选磁盘或文件仍已连接。"
            case EROFS: action = "请选择可写位置。"
            default: action = "请检查所选位置和磁盘状态。"
            }
            return "备份或恢复失败（\(failure.operation)，POSIX \(failure.code)：\(String(cString: strerror(failure.code)))）。\(state)\(action)"
        case .foundation(let failure):
            let underlying = failure.underlyingDomain.map { "；底层 \($0) \(failure.underlyingCode ?? 0)" } ?? ""
            return "备份或恢复失败（\(failure.operation)，\(failure.domain) \(failure.code)\(underlying)）。本次操作未发布新结果，已有文件未被覆盖；请检查所选位置、备份包或原文件。"
        }
    }
}

public enum ProjectBackup {
    public static func create(_ plan: ProjectBackupPlan, at destination: URL,
                              allowIncomplete: Bool = false) async throws -> ProjectBackupReceipt {
        try await create(plan, at: destination, allowIncomplete: allowIncomplete, checkpoint: { _ in })
    }

    // Internal seam: deterministic cancellation and source mutation tests without a public hook.
    static func create(_ plan: ProjectBackupPlan, at destination: URL, allowIncomplete: Bool = false,
                       checkpoint: @escaping @Sendable (Int) throws -> Void,
                       stageCheckpoint: @escaping @Sendable (URL) throws -> Void = { _ in },
                       markerCheckpoint: @escaping @Sendable (URL) throws -> Void = { _ in }) async throws -> ProjectBackupReceipt {
        let work = Task.detached(priority: .userInitiated) {
            try createSync(plan, at: destination, allowIncomplete: allowIncomplete,
                           checkpoint: checkpoint, stageCheckpoint: stageCheckpoint, markerCheckpoint: markerCheckpoint)
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Verification of a different, internally consistent package must never
    /// authorize discarding an edit. Compare every input, on the descriptor used to verify.
    struct RecoverySeal: Sendable, Equatable {
        let root: AssetFileFingerprint
        let manifest: AssetFileFingerprint
        let completion: AssetFileFingerprint

        fileprivate init(_ directory: Int32) throws {
            func fingerprint(_ descriptor: Int32) throws -> AssetFileFingerprint {
                var info = stat()
                guard fstat(descriptor, &info) == 0 else { throw ProjectStoreError.externalModification }
                return AssetFileFingerprint(info)
            }
            root = try fingerprint(directory)
            let m = try ProjectFiles.openRelativeFile(ProjectBackup.manifestName, in: directory)
            defer { Darwin.close(m) }
            let c = try ProjectFiles.openRelativeFile(ProjectBackup.markerName, in: directory)
            defer { Darwin.close(c) }
            manifest = try fingerprint(m)
            completion = try fingerprint(c)
        }
    }

    // Validate all dependencies of a draft at the last publication boundary.
    // The outer directory, manifest and completion stamp alone do not cover
    // an in-place edit to a nested input or to quick-creation.json.
    static func requireDraftArchive(_ plan: ProjectBackupPlan, at url: URL, seal: RecoverySeal) throws {
        let identities = try digestDraft(plan, at: url, seal: seal)
        try requireDraftIdentities(identities, plan: plan, at: url, seal: seal)
    }

    static func requireDraftArchives(_ archives: [VerifiedQuickDraftArchive],
                                     afterDigest: ((Int) throws -> Void)? = nil) throws {
        let identities = try archives.enumerated().map { index, archive in
            try Task.checkCancellation()
            let result = try digestDraft(archive.plan, at: archive.destination, seal: archive.seal)
            try afterDigest?(index)
            return result
        }
        // Do not put a potentially long digest pass between the last
        // pathname check of one package and the next.
        for (archive, expected) in zip(archives, identities) {
            try requireDraftIdentities(expected, plan: archive.plan, at: archive.destination, seal: archive.seal)
        }
    }

    private static func digestDraft(_ plan: ProjectBackupPlan, at url: URL, seal: RecoverySeal) throws -> [Identity] {
        let root = try directory(url)
        defer { Darwin.close(root) }
        guard try RecoverySeal(root) == seal else { throw ProjectStoreError.externalModification }
        var identities = [Identity]()
        for input in plan.files {
            try Task.checkCancellation()
            let fd = try relativeFile(input.relativePath, in: root)
            defer { Darwin.close(fd) }
            let before = try identity(fd)
            guard before.size == input.byteCount,
                  try digestFile(fd, expectedSize: input.byteCount) == input.sha256,
                  try identity(fd) == before else { throw ProjectStoreError.externalModification }
            identities.append(before)
        }
        return identities
    }

    private static func requireDraftIdentities(_ identities: [Identity], plan: ProjectBackupPlan,
                                               at url: URL, seal: RecoverySeal) throws {
        let now = try directory(url)
        defer { Darwin.close(now) }
        guard try RecoverySeal(now) == seal else { throw ProjectStoreError.externalModification }
        for (input, expected) in zip(plan.files, identities) {
            let fd = try relativeFile(input.relativePath, in: now)
            defer { Darwin.close(fd) }
            guard try identity(fd) == expected else { throw ProjectStoreError.externalModification }
        }
    }

    /// Match the particular backup just checked, including the selected file,
    /// after moving the old generation aside and before unlinking that file.
    static func requireArchived(_ pointer: WorkflowSnapshotPointer, at url: URL, seal: RecoverySeal) throws {
        let root = try directory(url)
        defer { Darwin.close(root) }
        guard try RecoverySeal(root) == seal else { throw ProjectStoreError.externalModification }
        let fd = try relativeFile(pointer.relativePath, in: root)
        defer { Darwin.close(fd) }
        let before = try identity(fd)
        guard before.size == pointer.byteCount,
              try digestFile(fd, expectedSize: UInt64(pointer.byteCount)) == pointer.sha256 else {
            throw ProjectStoreError.externalModification
        }
        let now = try directory(url)
        defer { Darwin.close(now) }
        let leaf = try relativeFile(pointer.relativePath, in: now)
        defer { Darwin.close(leaf) }
        guard try RecoverySeal(now) == seal, try identity(leaf) == before else { throw ProjectStoreError.externalModification }
    }

    struct VerifiedRecovery: Sendable {
        let seal: RecoverySeal
        // File identities include inode, size and both change timestamps.
        fileprivate let inputs: [Identity]

        func checkUnchanged(_ plan: ProjectBackupPlan, at url: URL) throws {
            try ProjectBackup.requireDraftIdentities(inputs, plan: plan, at: url, seal: seal)
        }
    }

    @discardableResult
    static func verifyRecovery(at backup: URL, id: UUID, plan: ProjectBackupPlan) async throws -> RecoverySeal {
        try await verifyRecoveryContents(at: backup, id: id, plan: plan).seal
    }

    static func verifyRecoveryContents(at backup: URL, id: UUID, plan: ProjectBackupPlan) async throws -> VerifiedRecovery {
        let work = Task.detached(priority: .userInitiated) {
            let location = try absolute(backup)
            try rejectPartial(location)
            let root = try directory(location)
            defer { Darwin.close(root) }
            let seal = try RecoverySeal(root)
            let manifest = try loadManifest(in: root)
            guard manifest.id == id, manifest.projectID == plan.projectID,
                  manifest.revision == plan.revision, manifest.missing.isEmpty,
                  manifest.files.count == plan.files.count else { throw ProjectStoreError.externalModification }
            let inputs = Dictionary(uniqueKeysWithValues: plan.files.map { ($0.relativePath, $0) })
            for file in manifest.files {
                guard let input = inputs[file.path], input.byteCount == file.byteCount,
                      input.sha256 == file.sha256 else { throw ProjectStoreError.externalModification }
            }
            let verified = VerifiedRecovery(seal: seal, inputs: try digestDraft(plan, at: location, seal: seal))
            try verified.checkUnchanged(plan, at: location)
            return verified
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Detect a read-only lock separately from a writable directory. Never
    /// acquire, replace or truncate it during the eligibility check.
    public static func requiresWritableCopy(at url: URL) -> Bool {
        guard let root = try? directory(url) else { return false }
        defer { Darwin.close(root) }
        var info = stat()
        guard fstatat(root, ".project.lock", &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return false }
        return faccessat(root, ".project.lock", W_OK, AT_EACCESS) != 0
    }

    private static func readOnlyInput(_ location: AssetFileLocation) throws -> Int32 {
        try AssetLocationFiles.withResolved(location) { url in
            let file = try absolute(url)
            let input = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
            guard input >= 0 else { throw io("open authorized asset") }
            return input
        }
    }

    /// Copy only a verified closure. Never acquire a write lock, recover jobs
    /// or migrate the source. Resolve a previously authorized link only when a
    /// verified project copy is unavailable. The new project inherits no links.
    public static func copyReadOnlyProject(at url: URL, to destination: URL) async throws {
        let work = Task.detached(priority: .userInitiated) {
            let source = try ProjectFiles.projectURL(url)
            let target = try ProjectFiles.projectURL(destination)
            guard target != source, !target.path.hasPrefix(source.path + "/") else {
                throw ProjectBackupError.unsafePath(target.path)
            }
            let root = try directory(source)
            defer { Darwin.close(root) }
            try ChatTemporaryStorage.requireOrdinaryProject(in: root)
            let location = try directoryIdentity(root)
            let parent = try directory(target.deletingLastPathComponent())
            defer { Darwin.close(parent) }
            try ProjectStore.requireExternalParent(parent, outside: root)
            let lock = openat(root, ".project.lock", O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
            guard lock >= 0 || errno == ENOENT else { throw io("open source lock") }
            defer { if lock >= 0 { Darwin.close(lock) } }
            if lock >= 0 {
                _ = try identity(lock)
                guard flock(lock, LOCK_SH | LOCK_NB) == 0 else { throw ProjectStoreError.externalModification }
            }
            let name = ProjectStore.manifestFilename
            let bytes = try ProjectStorageBudget.readManifest(in: root)
            let original = try JSONDecoder().decode(ProjectManifest.self, from: bytes)
            try ProjectFiles.validate(original, allowingLegacySchema: true)
            var inputs = [ProjectBackupInput]()
            var identities = [String: Identity]()
            var linked = [String: AssetFileLocation]()
            var missing = [String]()
            func capture(_ path: String, expected: String? = nil) throws {
                try validRelative(path)
                let fd = try relativeFile(path, in: root)
                defer { Darwin.close(fd) }
                let before = try identity(fd)
                let count = UInt64(before.size)
                let hash = try digestFile(fd, expectedSize: count)
                guard try identity(fd) == before, expected == nil || expected == hash else {
                    throw ProjectBackupError.integrity(path)
                }
                identities[path] = before
                inputs.append(.init(relativePath: path, sourceURL: source.appendingPathComponent(path),
                                    data: nil, sha256: hash, byteCount: count))
            }
            try capture(name, expected: digest(bytes))
            // A size-limited live chat can be a stub. Preserve its verified recovery
            // set, without adopting arbitrary siblings from the Recovery directory.
            try ProjectStore.includeRecoveredConversation(in: root) { path, data in
                try capture(path, expected: digest(data))
            }
            var absent = [String]()
            for path in ["quick-chat.json", "quick-creation.json"] {
                var info = stat()
                if fstatat(root, path, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    if path == "quick-chat.json" {
                        let bytes = try ProjectFiles.read(relative: path, in: root, limit: Int.max, cancellable: true)
                        try capture(path, expected: digest(bytes))
                        try ChatLedger.includeHistory(for: bytes, in: root) { relative, page in
                            try capture(relative, expected: digest(page))
                        }
                    } else { try capture(path) }
                }
                else if errno == ENOENT { absent.append(path) }
                else { throw io("check project sidecar") }
            }
            guard original.pendingAudioCaptures.isEmpty else {
                throw ProjectBackupError.incompleteRequiresConfirmation(original.pendingAudioCaptures.map(\.relativePath))
            }
            var references = [UUID: String]()
            if let pointer = original.workflowSnapshot {
                let raw = try ProjectFiles.read(relative: pointer.relativePath, in: root, limit: ProjectStorageBudget.workflowBytes)
                guard raw.count == pointer.byteCount, digest(raw) == pointer.sha256 else {
                    throw ProjectBackupError.integrity(pointer.relativePath)
                }
                let (data, _) = try WorkflowHistory.read(raw, in: root) { path, hash, _ in
                    try capture(path, expected: hash)
                }
                try ProjectStorageBudget.checkWorkflow(data)
                try capture(pointer.relativePath, expected: pointer.sha256)
                struct Header: Decodable { let version: Int }
                let decoder = JSONDecoder()
                let version = try decoder.decode(Header.self, from: data).version
                if WorkflowArchive.supportedVersions.contains(version),
                   try WorkflowArchiveInspection.unknownOperation(in: data) == nil {
                    var archive = try decoder.decode(WorkflowArchive.self, from: data)
                    try archive.unpackTextHistory()
                    for asset in archive.assets {
                        let ref = asset.reference
                        guard references.updateValue(ref.sha256, forKey: ref.assetID) == nil else {
                            throw ProjectBackupError.integrity(pointer.relativePath)
                        }
                    }
                }
            }
            for asset in original.assets {
                let expected = [asset.fileLocations?.sha256, references.removeValue(forKey: asset.id), asset.metadata.imageContentSHA256,
                                asset.metadata.audio?.contentSHA256, asset.metadata.video?.contentSHA256,
                                asset.metadata.pitch?.contentSHA256].compactMap { $0 }
                guard Set(expected).count <= 1 else { throw ProjectBackupError.integrity(asset.relativePath) }
                guard let locations = asset.fileLocations else {
                    try capture(asset.relativePath, expected: expected.first)
                    continue
                }
                try locations.validate()
                let path = asset.relativePath
                try validRelative(path)
                if locations.locations.contains(where: { $0.role == .projectCopy }),
                   (try? capture(path, expected: locations.sha256)) != nil {
                    guard inputs.last?.byteCount == locations.byteCount else { throw ProjectBackupError.integrity(path) }
                    continue
                }
                // Inspect only already-authorized copies of the pinned version.
                // Never ask for a parent directory or copy the bookmark.
                for location in locations.locations where location.role != .projectCopy {
                    try Task.checkCancellation()
                    guard let fd = try? readOnlyInput(location) else { continue }
                    defer { Darwin.close(fd) }
                    guard let before = try? identity(fd), UInt64(before.size) == locations.byteCount,
                          (try? digestFile(fd, expectedSize: locations.byteCount)) == locations.sha256,
                          (try? identity(fd)) == before else { continue }
                    identities[path] = before
                    linked[path] = location
                    inputs.append(.init(relativePath: path, sourceURL: location.url, data: nil,
                                        sha256: locations.sha256, byteCount: locations.byteCount))
                    break
                }
                if linked[path] == nil { missing.append(path) }
            }
            try Task.checkCancellation()
            if !missing.isEmpty { throw ProjectBackupError.incompleteRequiresConfirmation(missing) }
            guard references.isEmpty else { throw ProjectBackupError.integrity(name) }
            // Include only known, already published terminal files. The regular
            // recovery path can reconcile them on the copy without touching the source.
            var taskInfo = stat()
            if fstatat(root, "Tasks", &taskInfo, AT_SYMLINK_NOFOLLOW) == 0 {
                let tasks = try ProjectFiles.openRelativeDirectory("Tasks", in: root)
                defer { Darwin.close(tasks) }
                for name in try ProjectFiles.directoryNames(tasks) {
                    guard let id = ProjectFiles.taskOwner(name),
                          let job = original.jobs.first(where: { $0.id == id }) else { continue }
                    var parts = [name]
                    let file: String
                    switch job.request.input {
                    case .audio: parts.append("job"); file = "output.wav"
                    case .video: guard job.artifactIDs.isEmpty else { continue }; file = "output.mp4"
                    case .image: file = "image.png"
                    default: continue
                    }
                    let path = (["Tasks"] + parts + [file]).joined(separator: "/")
                    guard identities[path] == nil else { continue }
                    let task = try ProjectFiles.openRelativeDirectory(name, in: tasks)
                    defer { Darwin.close(task) }
                    var leaf = task
                    defer { if leaf != task { Darwin.close(leaf) } }
                    if parts.count == 2 {
                        if fstatat(task, "job", &taskInfo, AT_SYMLINK_NOFOLLOW) != 0 {
                            if errno == ENOENT { continue }
                            throw io("check task directory")
                        }
                        leaf = try ProjectFiles.openRelativeDirectory("job", in: task)
                    }
                    if fstatat(leaf, file, &taskInfo, AT_SYMLINK_NOFOLLOW) == 0 { try capture(path) }
                    else if errno != ENOENT { throw io("check task output") }
                }
            } else if errno != ENOENT { throw io("check tasks") }
            let plan = ProjectBackupPlan(projectID: original.id, revision: original.revision, files: inputs)
            let manifest = try makeManifest(plan, allowIncomplete: false)
            _ = try materialize(manifest, from: root, to: target, authorizedInputs: linked, prepare: { stage in
                for name in ["Tasks", "Audio"] {
                    let fd = try ProjectFiles.openOrCreateDirectory(name, in: stage)
                    Darwin.close(fd)
                }
                var migrated = try ProjectStore.loadAndMigrate(in: stage, migrationCheckpoint: nil)
                migrated.instanceID = UUID()
                for index in migrated.assets.indices { migrated.assets[index].fileLocations = nil }
                try ProjectFiles.validate(migrated)
                try ProjectFiles.writeManifest(migrated, in: stage, replacing: true)
            }, publicationCheckpoint: { _ in
                let current = try directory(source)
                defer { Darwin.close(current) }
                let now = try directory(target.deletingLastPathComponent())
                defer { Darwin.close(now) }
                try ProjectStore.requireExternalParent(now, outside: root)
                guard try directoryIdentity(current) == location, try directoryIdentity(now) == directoryIdentity(parent) else { throw ProjectStoreError.externalModification }
                if lock >= 0 {
                    let currentLock = try relativeFile(".project.lock", in: current)
                    defer { Darwin.close(currentLock) }
                    guard try identity(lock) == identity(currentLock) else { throw ProjectStoreError.externalModification }
                }
                for (path, expected) in identities {
                    let fd = try linked[path].map(readOnlyInput) ?? relativeFile(path, in: root)
                    defer { Darwin.close(fd) }
                    guard try identity(fd) == expected else { throw ProjectStoreError.externalModification }
                }
                for path in absent + (lock < 0 ? [".project.lock"] : []) {
                    var info = stat()
                    guard fstatat(root, path, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                        throw ProjectStoreError.externalModification
                    }
                }
            })
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    public static func verify(at backup: URL) async throws -> ProjectBackupReceipt {
        let work = Task.detached(priority: .userInitiated) { try verifySync(at: backup) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    public static func restore(at backup: URL, to destination: URL,
                               allowIncomplete: Bool = false) async throws -> ProjectBackupReceipt {
        try await restore(at: backup, to: destination, allowIncomplete: allowIncomplete, prepare: { _ in })
    }

    // The descriptor is borrowed for this synchronous call. The helper owns and closes it.
    static func restore(at backup: URL, to destination: URL, allowIncomplete: Bool = false,
                        prepare: @escaping @Sendable (Int32) throws -> Void,
                        preparationCheckpoint: @escaping @Sendable (URL) throws -> Void = { _ in },
                        publicationCheckpoint: @escaping @Sendable (URL) throws -> Void = { _ in }) async throws -> ProjectBackupReceipt {
        let work = Task.detached(priority: .userInitiated) {
            try restoreSync(at: backup, to: destination, allowIncomplete: allowIncomplete,
                            prepare: prepare, preparationCheckpoint: preparationCheckpoint,
                            publicationCheckpoint: publicationCheckpoint)
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}

private extension ProjectBackup {
    static let manifestName = "manifest.json"
    static let markerName = "complete.sha256"
    static let maxManifestBytes = 32 * 1024 * 1024
    static let maxEntries = 32_768
    static let chunkSize = 1024 * 1024

    struct Entry: Codable { let path: String; let sha256: String; let byteCount: UInt64 }
    struct DependencyFile: Codable { let path: String; let size: UInt64; let digest: String; let algorithm: String }
    struct Dependency: Codable { let catalogID: String; let revision: String; let files: [DependencyFile]; var relativeRoot: String? = nil }
    struct Manifest: Codable {
        let version: Int
        let id: UUID
        let projectID: UUID
        let revision: UInt64
        let createdAt: Date
        let files: [Entry]
        let modelDependencies: [Dependency]
        let missing: [String]
    }
    struct Identity: Equatable, Sendable {
        let device: dev_t; let inode: ino_t; let size: off_t
        let mtimeSec: Int; let mtimeNsec: Int
        let ctimeSec: Int; let ctimeNsec: Int
        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino; size = value.st_size
            mtimeSec = value.st_mtimespec.tv_sec; mtimeNsec = value.st_mtimespec.tv_nsec
            ctimeSec = value.st_ctimespec.tv_sec; ctimeNsec = value.st_ctimespec.tv_nsec
        }
    }
    struct DirectoryIdentity: Equatable {
        let device: dev_t; let inode: ino_t
        init(_ value: stat) { device = value.st_dev; inode = value.st_ino }
    }
    struct ReplacementDirectory {
        let url: URL
        let fd: Int32
        let owner: Int32
        let identity: DirectoryIdentity

        func close() {
            // The system directory is removed only if it is still ours and empty.
            var named = stat()
            if fstatat(owner, url.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
               named.st_mode & S_IFMT == S_IFDIR, DirectoryIdentity(named) == identity {
                _ = unlinkat(owner, url.lastPathComponent, AT_REMOVEDIR)
            }
            Darwin.close(owner)
            Darwin.close(fd)
        }
    }

    static func replacementDirectory(for target: URL, destinationParent: Int32) throws -> ReplacementDirectory {
        let temporary: URL
        do {
            temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: target, create: true)
        } catch { throw foundation("create same-volume replacement directory", error) }
        // Only the OS-created path is canonicalized; the selected destination keeps its
        // component-by-component O_NOFOLLOW traversal.
        guard let resolved = realpath(temporary.path, nil) else { throw io("resolve replacement directory") }
        defer { free(resolved) }
        let location = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let fd = try directory(location)
        do {
            let owner = try directory(location.deletingLastPathComponent())
            do {
                let identity = try directoryIdentity(fd)
                guard try namedDirectoryIdentity(location.lastPathComponent, in: owner) == identity else {
                    throw ProjectBackupError.integrity("replacement directory changed")
                }
                let destinationIdentity = try directoryIdentity(destinationParent)
                guard identity.device == destinationIdentity.device else {
                    throw ProjectBackupError.io("系统临时位置与目标不在同一卷；结果未发布。")
                }
                return ReplacementDirectory(url: location, fd: fd, owner: owner, identity: identity)
            } catch {
                var opened = stat(), named = stat()
                if fstat(fd, &opened) == 0,
                   fstatat(owner, location.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
                   named.st_mode & S_IFMT == S_IFDIR,
                   DirectoryIdentity(opened) == DirectoryIdentity(named) {
                    _ = unlinkat(owner, location.lastPathComponent, AT_REMOVEDIR)
                }
                Darwin.close(owner)
                throw error
            }
        } catch { Darwin.close(fd); throw error }
    }

    static func createSync(_ plan: ProjectBackupPlan, at destination: URL, allowIncomplete: Bool,
                           checkpoint: @Sendable (Int) throws -> Void,
                           stageCheckpoint: @Sendable (URL) throws -> Void,
                           markerCheckpoint: @Sendable (URL) throws -> Void) throws -> ProjectBackupReceipt {
        try Task.checkCancellation()
        let target = try absolute(destination)
        let manifest = try makeManifest(plan, allowIncomplete: allowIncomplete)
        // Reject an oversized index before creating the staging directory or copying media.
        let bytes: Data
        do { bytes = try JSONEncoder.backupEncoder.encode(manifest) }
        catch { throw foundation("encode backup manifest", error) }
        guard bytes.count <= maxManifestBytes else { throw ProjectBackupError.invalidPackage("manifest too large") }
        let parent = try directory(target.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let excluded = try plan.detachedFrom.map { try directory($0) }
        defer { if let excluded { Darwin.close(excluded) } }
        if let excluded { try ProjectStore.requireExternalParent(parent, outside: excluded) }
        try absent(target.lastPathComponent, in: parent)
        for input in plan.files where input.sourceURL != nil {
            let source = try absolute(input.sourceURL!)
            if source.path == target.path || source.path.hasPrefix(target.path + "/") || target.path.hasPrefix(source.path + "/") {
                throw ProjectBackupError.unsafePath(source.path)
            }
        }
        try capacity(for: manifest.files, in: parent)
        let staging = try replacementDirectory(for: target, destinationParent: parent)
        defer { staging.close() }
        let stageName = ".d-backup-\(UUID().uuidString).partial"
        guard mkdirat(staging.fd, stageName, 0o700) == 0 else { throw io("create staging directory") }
        let stage = try childDirectory(stageName, in: staging.fd)
        let stageURL = staging.url.appendingPathComponent(stageName, isDirectory: true)
        defer { Darwin.close(stage) }
        let ownedStage = try directoryIdentity(stage)
        var markerFD: Int32 = -1
        var published = false
        defer {
            // Keep partial evidence. Remove only the marker created by this invocation.
            if markerFD >= 0 {
                if !published {
                    var owned = stat(), named = stat()
                    if fstat(markerFD, &owned) == 0,
                       fstatat(stage, markerName, &named, AT_SYMLINK_NOFOLLOW) == 0,
                       owned.st_dev == named.st_dev, owned.st_ino == named.st_ino,
                       named.st_mode & S_IFMT == S_IFREG {
                        if unlinkat(stage, markerName, 0) == 0 { _ = fsync(stage) }
                    }
                }
                Darwin.close(markerFD)
            }
        }
        guard fsync(staging.fd) == 0 else { throw io("sync staging parent") }
        for (index, input) in plan.files.enumerated() {
            try Task.checkCancellation()
            let (folder, name) = try createParent(input.relativePath, in: stage)
            defer { Darwin.close(folder) }
            let output = try exclusiveFile(name, in: folder)
            do {
                if let data = input.data {
                    guard UInt64(data.count) == input.byteCount, digest(data) == input.sha256 else {
                        throw ProjectBackupError.integrity(input.relativePath)
                    }
                    try write(data, to: output)
                } else if let sourceURL = input.sourceURL {
                    func copyVerified(_ sourceURL: URL) throws {
                        let source = try sourceFile(sourceURL)
                        defer { Darwin.close(source) }
                        let before = try identity(source)
                        guard before.size >= 0, UInt64(before.size) == input.byteCount else {
                            throw ProjectBackupError.integrity(input.relativePath)
                        }
                        let copied = try transfer(source, to: output, expectedSize: input.byteCount)
                        try checkpoint(index)
                        guard copied == input.sha256,
                              try identity(source) == before,
                              try digestFile(source, expectedSize: input.byteCount) == input.sha256,
                              try identity(source) == before else { throw ProjectBackupError.integrity(input.relativePath) }
                        let current = try sourceFile(sourceURL)
                        defer { Darwin.close(current) }
                        guard try identity(current) == before else { throw ProjectBackupError.integrity(input.relativePath) }
                    }
                    if let scoped = input.scopedSource {
                        try AssetLocationFiles.withResolved(scoped, copyVerified)
                    } else { try copyVerified(sourceURL) }
                }
                guard fsync(output) == 0 else { throw io("sync backup file") }
            } catch {
                Darwin.close(output)
                throw error
            }
            Darwin.close(output)
            guard fsync(folder) == 0 else { throw io("sync backup directory") }
        }
        try writeSmall(bytes, named: manifestName, in: stage)
        try stageCheckpoint(stageURL)
        try Task.checkCancellation()
        _ = try inspect(manifest: manifest, in: stage, directory: target, verifyFiles: true)
        try absent(target.lastPathComponent, in: parent)
        try Task.checkCancellation()
        // All file and manifest validation precedes the marker. A failed partial is never complete.
        let marker = try exclusiveFile(markerName, in: stage)
        markerFD = marker
        try write(Data(digest(bytes).utf8), to: marker)
        guard fsync(marker) == 0 else { throw io("sync completion marker") }
        guard fsync(stage) == 0 else { throw io("sync completion directory") }
        try markerCheckpoint(stageURL)
        try Task.checkCancellation()
        try checkPublicationRoute(parent: parent, parentURL: target.deletingLastPathComponent(),
                                  stagingParent: staging.fd, stagingURL: staging.url,
                                  stage: stage, stageName: stageName, stageIdentity: ownedStage)
        if let excluded { try ProjectStore.requireExternalParent(parent, outside: excluded) }
        guard renameatx_np(staging.fd, stageName, parent, target.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            let failure = errno
            if failure == EEXIST { throw ProjectBackupError.alreadyExists(target.path) }
            throw io("publish backup package", code: failure)
        }
        published = true
        try checkPublishedTarget(target.lastPathComponent, in: parent, expected: ownedStage)
        guard fsync(staging.fd) == 0 else { throw io("sync replacement directory after backup publication", published: true) }
        guard fsync(parent) == 0 else { throw io("sync published backup parent", published: true) }
        return receipt(manifest, at: target)
    }

    static func verifySync(at backup: URL) throws -> ProjectBackupReceipt {
        do {
            let location = try absolute(backup)
            try rejectPartial(location)
            let root = try directory(location)
            defer { Darwin.close(root) }
            let manifest = try loadManifest(in: root)
            return try inspect(manifest: manifest, in: root, directory: location, verifyFiles: true)
        } catch ProjectBackupError.posix(let failure) {
            throw ProjectBackupError.posix(.init(operation: failure.operation, code: failure.code,
                                                 published: false, existingBackup: true))
        }
    }

    static func restoreSync(at backup: URL, to destination: URL, allowIncomplete: Bool,
                            prepare: @Sendable (Int32) throws -> Void,
                            preparationCheckpoint: @Sendable (URL) throws -> Void,
                            publicationCheckpoint: @Sendable (URL) throws -> Void) throws -> ProjectBackupReceipt {
        try Task.checkCancellation()
        let source = try absolute(backup), target = try absolute(destination)
        try rejectPartial(source)
        guard source.path != target.path, !source.path.hasPrefix(target.path + "/"),
              !target.path.hasPrefix(source.path + "/") else { throw ProjectBackupError.unsafePath(target.path) }
        let backupFD = try directory(source)
        defer { Darwin.close(backupFD) }
        let manifest = try loadManifest(in: backupFD)
        let verified = try inspect(manifest: manifest, in: backupFD, directory: source, verifyFiles: true)
        guard verified.complete || allowIncomplete else { throw ProjectBackupError.incompleteRequiresConfirmation(verified.missing) }
        return try materialize(manifest, from: backupFD, to: target, prepare: prepare,
                               preparationCheckpoint: preparationCheckpoint, publicationCheckpoint: publicationCheckpoint)
    }

    static func materialize(_ manifest: Manifest, from backupFD: Int32, to target: URL,
                            authorizedInputs: [String: AssetFileLocation] = [:],
                            prepare: (Int32) throws -> Void,
                            preparationCheckpoint: (URL) throws -> Void = { _ in },
                            publicationCheckpoint: (URL) throws -> Void = { _ in }) throws -> ProjectBackupReceipt {
        let parent = try directory(target.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        try absent(target.lastPathComponent, in: parent)
        try capacity(for: manifest.files, in: parent)
        let staging = try replacementDirectory(for: target, destinationParent: parent)
        defer { staging.close() }
        let stageName = ".d-restore-\(UUID().uuidString).partial"
        guard mkdirat(staging.fd, stageName, 0o700) == 0 else { throw io("create restore staging directory") }
        let stage = try childDirectory(stageName, in: staging.fd)
        let stageURL = staging.url.appendingPathComponent(stageName, isDirectory: true)
        defer { Darwin.close(stage) }
        let ownedStage = try directoryIdentity(stage)
        guard fsync(staging.fd) == 0 else { throw io("sync restore staging parent") }
        for entry in manifest.files {
            try Task.checkCancellation()
            let input = try authorizedInputs[entry.path].map(readOnlyInput) ?? relativeFile(entry.path, in: backupFD)
            defer { Darwin.close(input) }
            let before = try identity(input)
            let (folder, name) = try createParent(entry.path, in: stage)
            defer { Darwin.close(folder) }
            let output = try exclusiveFile(name, in: folder)
            do {
                guard try transfer(input, to: output, expectedSize: entry.byteCount) == entry.sha256,
                      try identity(input) == before else { throw ProjectBackupError.integrity(entry.path) }
                guard fsync(output) == 0 else { throw io("sync restored file") }
            } catch { Darwin.close(output); throw error }
            Darwin.close(output)
            guard fsync(folder) == 0 else { throw io("sync restore directory") }
        }
        // Check all original bytes before ProjectStore intentionally changes project.json.
        _ = try inspect(manifest: manifest, in: stage, directory: target, verifyFiles: true)
        try Task.checkCancellation()
        try checkPublicationRoute(parent: parent, parentURL: target.deletingLastPathComponent(),
                                  stagingParent: staging.fd, stagingURL: staging.url,
                                  stage: stage, stageName: stageName, stageIdentity: ownedStage)
        try preparationCheckpoint(stageURL)
        try prepare(stage)
        try publicationCheckpoint(stageURL)
        try Task.checkCancellation()
        guard fsync(stage) == 0 else { throw io("sync restore package") }
        try checkPublicationRoute(parent: parent, parentURL: target.deletingLastPathComponent(),
                                  stagingParent: staging.fd, stagingURL: staging.url,
                                  stage: stage, stageName: stageName, stageIdentity: ownedStage)
        guard renameatx_np(staging.fd, stageName, parent, target.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            let failure = errno
            if failure == EEXIST { throw ProjectBackupError.alreadyExists(target.path) }
            throw io("publish restore", code: failure)
        }
        try checkPublishedTarget(target.lastPathComponent, in: parent, expected: ownedStage)
        guard fsync(staging.fd) == 0 else { throw io("sync replacement directory after restore publication", published: true) }
        guard fsync(parent) == 0 else { throw io("sync published restore parent", published: true) }
        return receipt(manifest, at: target, restoredModels: restoredModels(manifest, at: target, root: stage))
    }

    // Only the store's one-file-per-asset layout can use the additional slots.
    // Arbitrary paths, model dependencies and the encoded index keep their old limits.
    static func fitsFileBudget<C: Collection>(_ paths: C, pages: Set<String> = []) -> Bool where C.Element == String {
        guard paths.count > maxEntries else { return true }
        guard paths.count <= maxEntries + ProjectStorageBudget.assets + pages.count else { return false }
        var ordinary = 0
        var assets = Set<UUID>()
        for path in paths {
            if pages.contains(path) { continue }
            let parts = path.split(separator: "/")
            if parts.count == 3, parts[0] == "WorkflowAssets",
               let id = UUID(uuidString: String(parts[1])), parts[2].hasPrefix("content."),
               assets.insert(id).inserted, assets.count <= ProjectStorageBudget.assets {
                continue
            }
            ordinary += 1
            if ordinary > maxEntries { return false }
        }
        return true
    }

    static func makeManifest(_ plan: ProjectBackupPlan, allowIncomplete: Bool) throws -> Manifest {
        let pages = Set(plan.files.compactMap { file in
            [ChatLedger.directory, WorkflowHistory.directory].contains { file.relativePath == $0 + "/" + file.sha256 + ".json" } ? file.relativePath : nil
        })
        guard fitsFileBudget(plan.files.lazy.map(\.relativePath), pages: pages), fitsFileBudget(plan.missing),
              plan.modelDependencies.count <= maxEntries else { throw ProjectBackupError.invalidPackage("too many entries") }
        guard plan.missing.isEmpty || allowIncomplete else { throw ProjectBackupError.incompleteRequiresConfirmation(plan.missing) }
        var paths = Set<String>()
        var entries = [Entry]()
        var total: UInt64 = 0
        for file in plan.files {
            try validRelative(file.relativePath)
            guard (file.sourceURL == nil) != (file.data == nil), validSHA(file.sha256),
                  paths.insert(file.relativePath.lowercased()).inserted else {
                throw ProjectBackupError.invalidPackage("invalid or duplicate file input")
            }
            let (sum, overflow) = total.addingReportingOverflow(file.byteCount)
            guard !overflow else { throw ProjectBackupError.invalidPackage("byte count overflow") }
            total = sum
            entries.append(Entry(path: file.relativePath, sha256: file.sha256, byteCount: file.byteCount))
        }
        try validateTree(entries.map(\.path))
        for path in plan.missing { try validRelative(path) }
        var dependencies = [Dependency]()
        var count = 0
        for item in plan.modelDependencies {
            guard validLabel(item.catalogID), validLabel(item.revision) else { throw ProjectBackupError.invalidPackage("invalid model identity") }
            count += item.files.count
            guard count <= maxEntries else { throw ProjectBackupError.invalidPackage("too many model files") }
            let files = try item.files.map { file -> DependencyFile in
                try validRelative(file.path)
                guard (file.digestAlgorithm == .sha256 && validSHA(file.sha256)) ||
                        (file.digestAlgorithm == .gitBlobSHA1 && validHex(file.sha256, length: 40)) else {
                    throw ProjectBackupError.invalidPackage("invalid model digest")
                }
                return DependencyFile(path: file.path, size: file.size, digest: file.sha256,
                                      algorithm: file.digestAlgorithm.rawValue)
            }
            if let root = item.relativeRoot { try validModelRoot(root) }
            dependencies.append(Dependency(catalogID: item.catalogID, revision: item.revision, files: files, relativeRoot: item.relativeRoot))
        }
        return Manifest(version: 1, id: UUID(), projectID: plan.projectID, revision: plan.revision,
                        createdAt: Date(), files: entries, modelDependencies: dependencies, missing: plan.missing)
    }

    static func loadManifest(in root: Int32) throws -> Manifest {
        let marker = try readSmall(markerName, in: root, limit: 64)
        let bytes = try readSmall(manifestName, in: root, limit: maxManifestBytes)
        guard marker == Data(digest(bytes).utf8) else { throw ProjectBackupError.integrity("completion marker") }
        let manifest: Manifest
        do { manifest = try JSONDecoder().decode(Manifest.self, from: bytes) }
        catch { throw foundation("decode backup manifest", error) }
        let pages = Set(manifest.files.compactMap { file in
            [ChatLedger.directory, WorkflowHistory.directory].contains { file.path == $0 + "/" + file.sha256 + ".json" } ? file.path : nil
        })
        guard manifest.version == 1, fitsFileBudget(manifest.files.lazy.map(\.path), pages: pages),
              fitsFileBudget(manifest.missing), manifest.modelDependencies.count <= maxEntries else {
            throw ProjectBackupError.invalidPackage("unsupported or oversized manifest")
        }
        var total: UInt64 = 0
        for item in manifest.files {
            try validRelative(item.path)
            guard validSHA(item.sha256) else { throw ProjectBackupError.invalidPackage("invalid file digest") }
            let (sum, overflow) = total.addingReportingOverflow(item.byteCount)
            guard !overflow else { throw ProjectBackupError.invalidPackage("byte count overflow") }
            total = sum
        }
        try validateTree(manifest.files.map(\.path))
        for path in manifest.missing { try validRelative(path) }
        var modelCount = 0
        for dependency in manifest.modelDependencies {
            guard validLabel(dependency.catalogID), validLabel(dependency.revision) else { throw ProjectBackupError.invalidPackage("model identity") }
            if let root = dependency.relativeRoot { try validModelRoot(root) }
            modelCount += dependency.files.count
            guard modelCount <= maxEntries else { throw ProjectBackupError.invalidPackage("too many model files") }
            for file in dependency.files {
                try validRelative(file.path)
                guard (file.algorithm == "sha256" && validSHA(file.digest)) ||
                        (file.algorithm == "gitBlobSHA1" && validHex(file.digest, length: 40)) else {
                    throw ProjectBackupError.invalidPackage("model digest")
                }
            }
        }
        return manifest
    }

    static func inspect(manifest: Manifest, in root: Int32, directory: URL, verifyFiles: Bool) throws -> ProjectBackupReceipt {
        if verifyFiles {
            for item in manifest.files {
                try Task.checkCancellation()
                let fd = try relativeFile(item.path, in: root)
                defer { Darwin.close(fd) }
                let before = try identity(fd)
                guard before.size >= 0, UInt64(before.size) == item.byteCount,
                      try digestFile(fd, expectedSize: item.byteCount) == item.sha256,
                      try identity(fd) == before else { throw ProjectBackupError.integrity(item.path) }
            }
        }
        if verifyFiles { try verifyHistoryIndexes(manifest, in: root) }
        return receipt(manifest, at: directory)
    }

    // Hashing only the files listed by a package cannot catch an omitted page.
    // Resolve the roots independently before publishing a backup or a restore.
    private static func verifyHistoryIndexes(_ manifest: Manifest, in root: Int32) throws {
        let entries = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.path, $0) })
        let history = manifest.files.filter { $0.path.hasPrefix(ChatLedger.directory + "/") }
        if let index = entries["quick-chat.json"] {
            guard let size = Int(exactly: index.byteCount) else { throw ProjectBackupError.integrity(index.path) }
            let data = try readSmall(index.path, in: root, limit: size)
            struct Format: Decodable { let chatArchive: Int? }
            if try JSONDecoder().decode(Format.self, from: data).chatArchive == 2 {
                let table = try JSONDecoder().decode(ChatLedger.Index.self, from: data)
                if table.inline == nil {
                    guard Set(table.pages.joined().map(\.path)) == Set(history.map(\.path)),
                          table.pages.joined().allSatisfy({ entries[$0.path]?.sha256 == $0.sha &&
                              entries[$0.path]?.byteCount == UInt64(exactly: $0.size) }) else {
                        throw ProjectBackupError.integrity(index.path)
                    }
                }
            } else if !history.isEmpty { throw ProjectBackupError.integrity(index.path) }
        } else if !history.isEmpty { throw ProjectBackupError.integrity("quick-chat.json") }

        // This also covers archived, non-current snapshots. Some recovery
        // packages contain no workflow at all.
        for item in manifest.files where item.path.hasPrefix("Workflows/") && item.path.hasSuffix(".json") {
            guard item.byteCount <= ProjectStorageBudget.workflowBytes else { throw ProjectBackupError.integrity(item.path) }
            let raw = try readSmall(item.path, in: root, limit: Int(item.byteCount))
            _ = try WorkflowHistory.read(raw, in: root) { path, sha, count in
                guard entries[path]?.sha256 == sha, entries[path]?.byteCount == UInt64(count) else {
                    throw ProjectBackupError.integrity(path)
                }
            }
        }
    }

    static func receipt(_ manifest: Manifest, at url: URL, restoredModels: [ProjectRestoredModel] = []) -> ProjectBackupReceipt {
        ProjectBackupReceipt(id: manifest.id, directory: url, complete: manifest.missing.isEmpty,
                             fileCount: manifest.files.count,
                             byteCount: manifest.files.reduce(0) { $0 + $1.byteCount }, missing: manifest.missing, restoredModels: restoredModels)
    }

    static func validModelRoot(_ path: String) throws {
        try validRelative(path)
        guard path.split(separator: "/").count == 2, path.hasPrefix("Models/"),
              UUID(uuidString: String(path.dropFirst(7))) != nil else { throw ProjectBackupError.invalidPackage("invalid model root") }
    }

    static func restoredModels(_ manifest: Manifest, at url: URL, root: Int32) -> [ProjectRestoredModel] {
        let entries = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.path, $0) })
        let roots = Set(manifest.files.compactMap { entry -> String? in
            let parts = entry.path.split(separator: "/")
            guard parts.count >= 3, parts[0] == "Models", UUID(uuidString: String(parts[1])) != nil else { return nil }
            return parts.prefix(2).joined(separator: "/")
        })
        func matches(_ dependency: Dependency, _ candidate: String) throws -> Bool {
            let prefix = candidate + "/"
            let expected = Set(dependency.files.map { prefix + $0.path })
            guard !expected.isEmpty, expected.count == dependency.files.count,
                  Set(entries.keys.filter { $0.hasPrefix(prefix) }) == expected else { return false }
            for file in dependency.files {
                guard let item = entries[prefix + file.path], item.byteCount == file.size else { return false }
                if file.algorithm == "sha256" { guard item.sha256 == file.digest else { return false } }
                else {
                    // Legacy manifests recorded catalog Git-blob digests for small
                    // configs. Recheck those bytes, not a guessed folder-name match.
                    guard file.size <= 32 * 1024 * 1024 else { return false }
                    let data = try readSmall(prefix + file.path, in: root, limit: Int(file.size))
                    var hash = Insecure.SHA1(); hash.update(data: Data("blob \(file.size)\0".utf8)); hash.update(data: data)
                    guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.digest else { return false }
                }
            }
            return true
        }
        return manifest.modelDependencies.enumerated().map { index, dependency in
            let id = dependency.relativeRoot ?? "legacy-\(index)-" + dependency.catalogID
            do {
                let candidates = try (dependency.relativeRoot.map { [$0] } ?? Array(roots)).filter { try matches(dependency, $0) }
                guard candidates.count == 1, let candidate = candidates.first else {
                    return .init(id: id, catalogID: dependency.catalogID, revision: dependency.revision, directory: nil,
                        diagnostic: candidates.isEmpty ? "Restored model files do not match a complete recorded file set." : "More than one restored copy matches this legacy model record; no copy was chosen.",
                        diagnosticCode: candidates.isEmpty ? "files.restore.modelMismatch" : "files.restore.modelAmbiguous")
                }
                return .init(id: id, catalogID: dependency.catalogID, revision: dependency.revision,
                    directory: url.appendingPathComponent(candidate, isDirectory: true), diagnostic: nil)
            } catch {
                return .init(id: id, catalogID: dependency.catalogID, revision: dependency.revision, directory: nil, diagnostic: error.localizedDescription)
            }
        }
    }

    static func validRelative(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("/"),
              !path.contains("\\"), !path.contains("\0"),
              path == path.precomposedStringWithCanonicalMapping else { throw ProjectBackupError.unsafePath(path) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }),
              parts.first != Substring(manifestName), parts.first != Substring(markerName) else {
            throw ProjectBackupError.unsafePath(path)
        }
    }

    static func validateTree(_ paths: [String]) throws {
        let names = paths.map { $0.lowercased() }
        let unique = Set(names)
        guard unique.count == names.count else { throw ProjectBackupError.invalidPackage("duplicate paths") }
        for path in names {
            var parts = path.split(separator: "/")
            while parts.count > 1 {
                parts.removeLast()
                guard !unique.contains(parts.joined(separator: "/")) else {
                    throw ProjectBackupError.invalidPackage("file and directory collision")
                }
            }
        }
    }

    static func validHex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func validSHA(_ value: String) -> Bool { validHex(value, length: 64) }
    static func validLabel(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    static func absolute(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), url.standardizedFileURL.path == url.path else {
            throw ProjectBackupError.unsafePath(url.path)
        }
        if url.path != "/" { try validAbsoluteComponents(url.path) }
        return url
    }
    static func validAbsoluteComponents(_ path: String) throws {
        for part in path.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part != ".", part != "..", !part.contains("\\"), !part.contains("\0") else {
                throw ProjectBackupError.unsafePath(path)
            }
        }
    }
    static func directory(_ url: URL) throws -> Int32 {
        let location = try absolute(url)
        var current = Darwin.open("/", O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw io("open root") }
        if location.path == "/" { return current }
        for component in location.path.dropFirst().split(separator: "/") {
            let next = openat(current, String(component), O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = errno
            Darwin.close(current)
            guard next >= 0 else { throw io("open directory", code: failure) }
            current = next
        }
        return current
    }
    static func childDirectory(_ name: String, in parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw io("open child directory") }
        return fd
    }
    static func directoryIdentity(_ fd: Int32) throws -> DirectoryIdentity {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw io("stat directory") }
        guard value.st_mode & S_IFMT == S_IFDIR else { throw ProjectBackupError.unsafePath("non-directory") }
        return DirectoryIdentity(value)
    }
    static func namedDirectoryIdentity(_ name: String, in parent: Int32,
                                       published: Bool = false) throws -> DirectoryIdentity {
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw io("stat named directory", published: published)
        }
        guard value.st_mode & S_IFMT == S_IFDIR else { throw ProjectBackupError.unsafePath(name) }
        return DirectoryIdentity(value)
    }
    static func checkPublicationRoute(parent: Int32, parentURL: URL,
                                      stagingParent: Int32, stagingURL: URL,
                                      stage: Int32, stageName: String, stageIdentity: DirectoryIdentity) throws {
        let route = try directory(parentURL)
        defer { Darwin.close(route) }
        let stagingRoute = try directory(stagingURL)
        defer { Darwin.close(stagingRoute) }
        guard try directoryIdentity(route) == directoryIdentity(parent),
              try directoryIdentity(stagingRoute) == directoryIdentity(stagingParent),
              try directoryIdentity(stage) == stageIdentity,
              try namedDirectoryIdentity(stageName, in: stagingParent) == stageIdentity else {
            throw ProjectBackupError.integrity("staging directory or destination parent changed")
        }
    }
    static func checkPublishedTarget(_ name: String, in parent: Int32,
                                     expected: DirectoryIdentity) throws {
        var named = stat()
        guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw io("stat published directory", published: true)
        }
        guard named.st_mode & S_IFMT == S_IFDIR, DirectoryIdentity(named) == expected else {
            throw ProjectBackupError.publishedIntegrity("published directory identity changed")
        }
    }
    static func rejectPartial(_ url: URL) throws {
        let name = url.lastPathComponent
        guard !((name.hasPrefix(".d-backup-") || name.hasPrefix(".d-restore-")) && name.hasSuffix(".partial")) else {
            throw ProjectBackupError.invalidPackage("staging directory is incomplete")
        }
    }
    static func createParent(_ path: String, in root: Int32) throws -> (Int32, String) {
        var parts = path.split(separator: "/").map(String.init)
        let name = parts.removeLast()
        var current = dup(root)
        guard current >= 0 else { throw io("duplicate directory") }
        for component in parts {
            if mkdirat(current, component, 0o700) == 0 {
                if fsync(current) != 0 {
                    let failure = errno
                    Darwin.close(current)
                    throw io("sync new directory entry", code: failure)
                }
            } else {
                let failure = errno
                if failure != EEXIST {
                    Darwin.close(current)
                    throw io("create backup directory", code: failure)
                }
            }
            let next = openat(current, component, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = errno
            Darwin.close(current)
            guard next >= 0 else { throw io("open backup directory", code: failure) }
            current = next
        }
        return (current, name)
    }
    static func relativeFile(_ path: String, in root: Int32) throws -> Int32 {
        try validRelative(path)
        var parts = path.split(separator: "/").map(String.init)
        let name = parts.removeLast()
        var current = dup(root)
        guard current >= 0 else { throw io("duplicate directory") }
        for part in parts {
            let next = openat(current, part, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = errno
            Darwin.close(current)
            guard next >= 0 else { throw io("open package directory", code: failure) }
            current = next
        }
        let fd = openat(current, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let failure = errno
        Darwin.close(current)
        guard fd >= 0 else { throw io("open package file", code: failure) }
        do { _ = try identity(fd); return fd } catch { Darwin.close(fd); throw error }
    }
    static func sourceFile(_ url: URL) throws -> Int32 {
        let location = try absolute(url)
        let parent = try directory(location.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let fd = openat(parent, location.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw io("open source file") }
        do { _ = try identity(fd); return fd } catch { Darwin.close(fd); throw error }
    }
    static func identity(_ fd: Int32) throws -> Identity {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw io("stat file") }
        guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1, value.st_size >= 0 else {
            throw ProjectBackupError.unsafePath("nonregular or linked file")
        }
        return Identity(value)
    }
    static func absent(_ name: String, in parent: Int32) throws {
        var value = stat()
        if fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { throw ProjectBackupError.alreadyExists(name) }
        let failure = errno
        guard failure == ENOENT else { throw io("check destination", code: failure) }
    }
    static func exclusiveFile(_ name: String, in folder: Int32) throws -> Int32 {
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw io("create backup file") }
        return fd
    }
    static func writeSmall(_ data: Data, named name: String, in folder: Int32) throws {
        let fd = try exclusiveFile(name, in: folder)
        do { try write(data, to: fd); guard fsync(fd) == 0 else { throw io("sync metadata") } }
        catch { Darwin.close(fd); throw error }
        Darwin.close(fd)
        guard fsync(folder) == 0 else { throw io("sync metadata directory") }
    }
    static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try Task.checkCancellation()
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), min(chunkSize, bytes.count - offset))
                if count < 0 && errno == EINTR { continue }
                if count < 0 { throw io("write file") }
                guard count > 0 else { throw ProjectBackupError.io("write file returned zero bytes") }
                offset += count
            }
        }
    }
    static func transfer(_ source: Int32, to target: Int32, expectedSize: UInt64) throws -> String {
        guard lseek(source, 0, SEEK_SET) == 0 else { throw io("seek source") }
        var hasher = SHA256(), total: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw io("read source") }
            if count == 0 { break }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(count))
            guard !overflow, sum <= expectedSize else { throw ProjectBackupError.integrity("source size changed") }
            total = sum
            hasher.update(data: Data(buffer.prefix(count)))
            try write(Data(buffer.prefix(count)), to: target)
        }
        guard total == expectedSize else { throw ProjectBackupError.integrity("source size changed") }
        return hex(hasher.finalize())
    }
    static func digestFile(_ fd: Int32, expectedSize: UInt64) throws -> String {
        guard lseek(fd, 0, SEEK_SET) == 0 else { throw io("seek file") }
        var hasher = SHA256(), total: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw io("read file") }
            if count == 0 { break }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(count))
            guard !overflow, sum <= expectedSize else { throw ProjectBackupError.integrity("file size changed") }
            total = sum
            hasher.update(data: Data(buffer.prefix(count)))
        }
        guard total == expectedSize else { throw ProjectBackupError.integrity("file size changed") }
        return hex(hasher.finalize())
    }
    static func readSmall(_ name: String, in root: Int32, limit: Int) throws -> Data {
        // Package metadata names are reserved and cannot enter validRelative;
        // nested restored-model files still traverse every parent with O_NOFOLLOW.
        let fd = name.contains("/") ? try relativeFile(name, in: root) : openat(root, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw io("open package metadata") }
        defer { Darwin.close(fd) }
        let before = try identity(fd)
        guard before.size <= limit else { throw ProjectBackupError.invalidPackage("metadata too large") }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw io("read metadata") }
            if count == 0 { break }
            guard data.count <= limit - count else { throw ProjectBackupError.invalidPackage("metadata too large") }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard try identity(fd) == before else { throw ProjectBackupError.integrity("metadata changed") }
        return data
    }
    static func capacity(for files: [Entry], in fd: Int32) throws {
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { throw io("check free space") }
        let needed = files.reduce(UInt64(0)) { $0 + $1.byteCount }
        let (required, requiredOverflow) = needed.addingReportingOverflow(UInt64(maxManifestBytes))
        let (available, overflow) = UInt64(volume.f_bavail).multipliedReportingOverflow(by: UInt64(volume.f_bsize))
        guard !requiredOverflow, !overflow, available >= required else { throw ProjectBackupError.insufficientSpace }
    }
    static func digest(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
    static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    static func io(_ action: String, code: Int32 = errno, published: Bool = false) -> ProjectBackupError {
        .posix(.init(operation: action, code: code, published: published, existingBackup: false))
    }
    static func foundation(_ action: String, _ error: Error) -> ProjectBackupError {
        let primary = error as NSError
        let underlying = primary.userInfo[NSUnderlyingErrorKey] as? NSError
        return .foundation(.init(operation: action, domain: primary.domain, code: primary.code,
                                 underlyingDomain: underlying?.domain, underlyingCode: underlying?.code))
    }
}

private extension JSONEncoder {
    static var backupEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
