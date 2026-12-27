import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

public actor ModelLibrary {
    private struct FileProgress: Codable, Sendable {
        var completed: UInt64
        var identity: ModelFileIdentity
        var entityTagDigest: Data?
    }
    private struct StoredRecord: Codable, Sendable {
        var record: ModelRecord
        var bookmark: Data?
        var foreignGrant: ModelLocalFileSelection.ForeignGrant?
        var recipeIdentity: String?
        var precedingRecipeIdentity: String?
        var needsWanTokenizerUpgrade: Bool?
        var files: [String: FileProgress] = [:]
        var verifiedFiles: [String: ModelFileIdentity] = [:]
        var verifiedDirectories: [String: ModelFileIdentity]?
        var verifiedRoot: ModelFileIdentity?
        var localSourceRoots: [ModelFileIdentity]?
        var publicationRoot: ModelFileIdentity?
        var control: ModelResourceControl?
        var deletion: DeletionIntent?
        var retiredLocations: [RetiredLocation]?
    }
    private struct LocalPublication: Codable { let record: StoredRecord; let stagePath: String? }
    private struct PreparedPublication: Codable {
        let record: StoredRecord
        let parentBookmark: Data
        let parentIdentity: ModelFileIdentity
        let stageLeaf: String
        let finalLeaf: String
    }
    private struct RetiredLocation: Codable, Sendable { let url: URL; let root: ModelFileIdentity? }
    private struct DeletionIntent: Codable, Sendable {
        let path: String
        let root: ModelFileIdentity
        let files: [String: ModelFileIdentity]
    }
    private struct DiskState: Codable {
        var schemaVersion = 2
        var libraryID = UUID()
        var revision: UInt64 = 0
        var rootBookmark: Data?
        var rootURL: URL?
        var rootIdentity: ModelFileIdentity?
        var rootVolumeUUID: String?
        // One explicit remount recovery at a time; never an identity bypass for execution.
        var rootDeviceBeforeRemount: Int64?
        var downloadCredentialBookmark: Data?
        var downloadCredentialAccount: String?
        var records: [StoredRecord] = []
        var downloads: [ModelDownloadTask]?
        var queueState: ModelDownloadQueueState?
    }
    private let now: @Sendable () -> Date
    private let sleepUntil: @Sendable (Date) async throws -> Void
    private let credentialServices: ModelCredentialServices
    private let checkpoint: @Sendable (String) throws -> Void
    private let wanPreparation: ModelWanPreparation.Converter?
    private let acePreparation: ModelACEPreparation.Converter?
    private var acePreparationJob: Task<Void, Error>?
    private let stateDirectory: ModelDirectory
    private let stateLock: ModelFileHandle
    /// Immutable for the lifetime of this owner. An unavailable index never
    /// becomes a fresh, writable library, even on shutdown or root selection.
    public nonisolated let indexFailure: ModelLibraryError?
    private let catalog: [ModelCatalogEntry]
    private let transport: any ModelRangeTransport
    private let sourceBaseURL: URL?
    private let availableBytesOverride: UInt64?
    private var inlineDownloadCredential: ModelDownloadCredential?
    private var credentialIntent = UUID()
    private var disk: DiskState { didSet { stateDidChange() } }
    private var rootScope: ModelScopedLocation?
    private var connectionID = UUID()
    private var libraryRoot: ModelDirectory?
    private var preparedRecoveryIssue: (id: ModelID, message: String, code: String?, arguments: [String: String]?)?
    private var aceRecoveryFailures: [String: ACERecoveryFailure] = [:]
    private var pendingACESetAsideName: String?
    private var aceJournalOwners: [String: ModelID] = [:]
    // The exact journal was unlinked, but its parent directory still needs syncing.
    private var removedACEJournalsAwaitingSync: [String: ModelFileIdentity] = [:]
    private var libraryLock: ModelFileHandle?
    private var externalScopes: [ModelID: ModelScopedLocation] = [:]
    private typealias ForeignRead = (scope: ModelScopedLocation, library: ForeignInstallations, source: ModelDirectory)
    private var foreignReads: [UUID: ForeignRead] = [:]
    private var localInspections: [UUID: Task<[ModelLocalFileSelection], any Error>] = [:]
    private var workers: [ModelID: Task<Void, Never>] = [:]
    private var leases: [UUID: ModelUsageLease] = [:] { didSet { stateDidChange() } }
    private var preparationJobs: [ModelID: (job: Task<URL, any Error>, lease: ModelUsageLease, scope: ModelScopedLocation)] = [:]
    private var accepting = true
    private var queueError: String? { didSet { queueErrorCode = nil; queueErrorArguments = nil; stateDidChange(urgent: true) } }
    private var queueErrorCode: String?
    private var queueErrorArguments: [String: String]?
    private var retryWake: Task<Void, Never>?
    private var activeDownload: (task: UUID, attempt: UUID, generation: UUID, resource: ModelID)?
    private var queuePausing = false
    private var cleanupReservations: Set<ModelID> = []
    private var cancelledOperations: Set<ModelID> = []
    private var localRegistrationFailures: [ModelID: any Error] = [:]
    private var copyJob: Task<[String: ModelFileIdentity], any Error>?
    // One explicit local-add command spans verification, copy/preparation and
    // registration. Phase workers still own their existing leases and guards.
    private var localAddition: (id: UUID, job: Task<ModelID, any Error>)?
    private var downloadPreparationID: UUID?
    // Conversion jobs cannot share a worker. Reserve their remaining peak on
    // the library volume until the owning job confirms cleanup.
    // Detached conversion reports only completed files. One job owns the
    // reservation until drain, even after the last byte has reached the volume.
    private nonisolated let wanStaging = Mutex<(ModelDirectory, String)?>(nil)
    private var aceStaging: ModelDirectory?
    private nonisolated let remainingConversion = Mutex<UInt64>(0)
    private var conversionBytes: UInt64 {
        get { remainingConversion.withLock { $0 } }
        set { remainingConversion.withLock { $0 = newValue } }
    }
    private var additionBytes: UInt64 = 0
    private var downloadPreparedValidator: (@Sendable (URL) async throws -> ModelReference)?
    private var currentCopy: ModelCopyProgress? { didSet { stateDidChange() } }
    private var copyKnownFiles: [String: ModelFileIdentity] = [:]
    private var copyKnownDirectories: [String: ModelFileIdentity] = [:]
    private static let chunkBytes: UInt64 = 16 * 1024 * 1024

    private static let invalidIndex = ModelLibraryError.integrity("模型库索引版本无效或记录重复，原文件已保留。", presentationCode: "model.failure.libraryIndexInvalid")
    private static let missingRecord = ModelLibraryError.unavailable("模型记录不存在。", presentationCode: "model.failure.modelRecordMissing")

    // encodeIfPresent drops explicit nulls. Accept that only for known optional
    // fields at their own level, never for a future field whose value is null.
    private static let nullableStartupFields: [[String]: Set<String>] = [
        []: ["rootBookmark", "rootURL", "rootIdentity", "rootVolumeUUID", "rootDeviceBeforeRemount",
             "downloadCredentialBookmark", "downloadCredentialAccount", "downloads", "queueState"],
        ["localPublication"]: ["stagePath"],
        ["records"]: ["bookmark", "foreignGrant", "recipeIdentity", "precedingRecipeIdentity", "needsWanTokenizerUpgrade",
                      "verifiedDirectories", "verifiedRoot", "localSourceRoots", "publicationRoot", "control",
                      "deletion", "retiredLocations"],
        ["records", "record"]: ["error", "errorCode", "errorArguments", "spaceFailure", "locationIssue", "directory"],
        ["records", "retiredLocations"]: ["root"],
        ["records", "control"]: ["downloadOwner", "parentResourceID", "executionRevision", "retryNotBefore",
                                 "automaticRegistrationRevoked", "preparationRecipe", "weightPreparationConsent",
                                 "executionCopyID", "requiredPaths", "requiresTokenizerUpgrade", "lastVerified", "lastAccessCheck"],
        ["records", "control", "events"]: ["date", "result"],
        ["downloads"]: ["earliestRetry", "error", "errorCode", "errorArguments", "spaceFailure",
                        "firstError", "firstErrorCode", "firstErrorArguments", "firstSpaceFailure",
                        "postActionError", "postActionErrorCode", "postActionErrorArguments", "createdAt",
                        "acquisitionSnapshot", "completedAt", "preparationConsent", "preparationRunning", "preparedResourceID"],
        ["downloads", "acquisitionSnapshot", "disclosure", "components"]: ["license"],
        ["downloads", "acquisitionSnapshot", "disclosure", "components", "sources"]: ["revision", "sha256"]
    ]

    // Codable ignores extra fields. Before recovery can publish a new index,
    // require every input key to survive decoding, including inside each array
    // element. Legacy omissions may gain defaults and dictionaries keep their
    // own keys. Do not compare scalar values via NSNumber (UInt64, dates).
    private static func decodeForStartup<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        let value = try JSONDecoder().decode(type, from: data)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(value)
        if encoded == data { return value }

        func retainsFields(_ input: Any, _ output: Any, path: [String]) -> Bool {
            if let fields = input as? [String: Any] {
                guard let known = output as? [String: Any] else { return false }
                for (key, child) in fields {
                    guard let other = known[key] else {
                        guard child is NSNull, nullableStartupFields[path]?.contains(key) == true else { return false }
                        continue
                    }
                    guard child is [String: Any] || child is [Any] else { continue }
                    // Both publication journals embed the same StoredRecord as the index.
                    let journalRecord = type != DiskState.self && path.count == 1 && key == "record"
                    let childPath = journalRecord ? ["records"] : path + [key]
                    guard retainsFields(child, other, path: childPath) else { return false }
                }
            } else if let items = input as? [Any] {
                guard let known = output as? [Any], known.count == items.count else { return false }
                for (item, other) in zip(items, known) where !retainsFields(item, other, path: path) { return false }
            }
            return true
        }
        let root = type == DiskState.self ? [] : [type == LocalPublication.self ? "localPublication" : "preparedPublication"]
        guard try retainsFields(JSONSerialization.jsonObject(with: data), JSONSerialization.jsonObject(with: encoded), path: root) else {
            throw invalidIndex
        }
        return value
    }

    public init(stateDirectory: URL, wanPreparation: (@Sendable (URL, URL) async throws -> Void)? = nil, acePreparation: (@Sendable (URL, URL) async throws -> Void)? = nil) async throws {
        try await self.init(stateDirectory: stateDirectory, catalog: ModelCatalog.entries(), wanPreparation: wanPreparation, acePreparation: acePreparation)
    }

    /// Keep the same locked owner in every workbench session. Only index
    /// validation can degrade here. Lock, catalog and publication failures throw.
    public init(workbenchStateDirectory: URL, wanPreparation: (@Sendable (URL, URL) async throws -> Void)? = nil,
                acePreparation: (@Sendable (URL, URL) async throws -> Void)? = nil) async throws {
        try await self.init(stateDirectory: workbenchStateDirectory, catalog: ModelCatalog.entries(),
                            wanPreparation: wanPreparation, acePreparation: acePreparation, tolerateInvalidIndex: true)
    }

    /// Internal seams use tiny deterministic catalogs and loopback HTTP; production is fixed and HTTPS-only.
    init(stateDirectory: URL, catalog: [ModelCatalogEntry],
         transport: any ModelRangeTransport = URLSessionModelRangeTransport(), sourceBaseURL: URL? = nil, availableBytesOverride: UInt64? = nil, wanPreparation: ModelWanPreparation.Converter? = nil, acePreparation: ModelACEPreparation.Converter? = nil,
         now: @escaping @Sendable () -> Date = { Date() },
         sleepUntil: @escaping @Sendable (Date) async throws -> Void = { deadline in try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) },
         credentialServices: ModelCredentialServices = .init(),
         tolerateInvalidIndex: Bool = false,
         checkpoint: @escaping @Sendable (String) throws -> Void = { _ in }) async throws {
        try Self.validateCatalog(catalog)
        if let sourceBaseURL {
            guard let components = URLComponents(url: sourceBaseURL, resolvingAgainstBaseURL: false),
                  components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
                  components.path.isEmpty || components.path == "/",
                  components.scheme == "https" ||
                    (components.scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(components.host ?? "")) else {
                throw ModelLibraryError.invalidCatalog("下载来源 URL 不安全。", presentationCode: "model.failure.unsafeDownloadURL")
            }
        }
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let directory = try ModelDirectory(ModelDirectory.canonicalURL(stateDirectory))
        self.stateDirectory = directory
        let lock = try Self.lock(in: directory, path: "model-library.lock")
        stateLock = lock.handle
        self.transport = transport; self.sourceBaseURL = sourceBaseURL
        self.availableBytesOverride = availableBytesOverride
        self.wanPreparation = wanPreparation; self.acePreparation = acePreparation
        self.now = now; self.sleepUntil = sleepUntil; self.checkpoint = checkpoint; self.credentialServices = credentialServices
        let index: StartupIndex
        do {
            let original = try Self.exists("index.json", in: directory) ? directory.read("index.json", maximum: 32 * 1024 * 1024) : nil
            if original == nil {
                // A prior owner leaves its lock in place. A restored workbench
                // directory may also contain backups or journals without it.
                let files = tolerateInvalidIndex ? try directory.entries(expectedPaths: ["model-library.lock"]) : nil
                guard lock.created, files == nil || (files?.count == 1 && files?["model-library.lock"] != nil) else {
                    throw ModelLibraryError.integrity("Missing index.json.", presentationCode: "model.library.indexMissing")
                }
            }
            index = try Self.validateIndex(original, in: directory, catalog: catalog)
        } catch {
            guard tolerateInvalidIndex, !(error is CancellationError) else { throw error }
            let cause = WorkflowIssue.presentation(for: error)?.code
            let code = cause == "model.library.indexNewer" || cause == "model.library.indexMissing"
                ? cause : "model.library.indexRecovery"
            indexFailure = .unavailable(error.localizedDescription, presentationCode: code,
                                        arguments: WorkflowIssue.causeArguments(for: error))
            self.catalog = []
            disk = DiskState(downloads: [])
            accepting = false
            return
        }
        indexFailure = nil
        self.catalog = catalog
        disk = index.state
        let originalIndex = index.original
        let updatedACEInventory = index.updatedACEInventory
        if index.correctedACESources, let originalIndex {
            // Recovery can persist records before the final startup write.
            // Never reuse the backup of the earlier URL-only correction.
            try checkpoint(updatedACEInventory ? "aceDataInventory.backup" : "aceSourceCorrection.backup")
            let backup = updatedACEInventory ? "index.ace-data-v1.backup.json" : "index.ace-source-v1.backup.json"
            if try Self.exists(backup, in: directory) {
                guard try directory.read(backup, maximum: 32 * 1024 * 1024) == originalIndex else {
                    throw ModelLibraryError.integrity("ACE source backup differs; existing files and index were not replaced.", presentationCode: "model.failure.aceSourceBackupConflict")
                }
            } else { try directory.atomicWrite(originalIndex, to: backup) }
        }
        if let bookmark = disk.rootBookmark {
            do {
                let scope = try ModelScopedLocation.restore(bookmark)
                try attachRoot(scope, create: false)
            } catch { libraryRoot = nil; rootScope = nil }
        }
        try recoverLocalPublication()
        recoverACEJournalsAtStartup()
        do { try recoverPreparedPublication() }
        catch {
            if let id = index.pendingPreparedID { preparedRecoveryIssue = (id, error.localizedDescription, WorkflowIssue.presentation(for: error)?.code ?? "modelManagement.operationFailed", WorkflowIssue.presentation(for: error)?.arguments) }
            else { throw error }
        }
        for value in disk.records where value.record.storage == .external {
            if let bookmark = value.bookmark {
                do { externalScopes[value.record.id] = try ModelScopedLocation.restore(bookmark, readOnly: true) }
                catch { }
            }
        }
        let foreignIDs = Set(disk.records.filter { $0.record.storage == .foreignLibrary }.map { $0.record.id })
        if !foreignIDs.isEmpty { checkAvailabilityNow(ids: foreignIDs) }
        if index.migratedWan, let originalIndex {
            try checkpoint("wanTokenizerMigration.backup")
            let backup = "index.wan-tokenizer-v1.backup.json"
            if try Self.exists(backup, in: directory) {
                guard try directory.read(backup, maximum: 32 * 1024 * 1024) == originalIndex else {
                    throw ModelLibraryError.integrity("Wan 升级备份已存在且内容不同，未修改索引。", presentationCode: "model.failure.wanUpgradeBackupConflict")
                }
            } else { try directory.atomicWrite(originalIndex, to: backup) }
        }
        if disk.schemaVersion == 1, let originalIndex {
            try checkpoint("migration.backup")
            let backup = "index.v1.backup.json"
            if try Self.exists(backup, in: directory) {
                guard try directory.read(backup, maximum: 32 * 1024 * 1024) == originalIndex else {
                    throw ModelLibraryError.integrity("旧索引备份已存在且内容不同；原索引未修改。", presentationCode: "model.failure.legacyIndexBackupConflict")
                }
            } else { try directory.atomicWrite(originalIndex, to: backup) }
        }
        disk.schemaVersion = 2
        disk.queueState = .waitingForResume
        try persist()
    }

    private struct StartupIndex {
        let state: DiskState
        let original: Data?
        let pendingPreparedID: ModelID?
        let correctedACESources: Bool
        let updatedACEInventory: Bool
        let migratedWan: Bool
    }

    // Validate the full index, including queue ownership, before any bookmark
    // restoration, journal recovery or migration can write to either directory.
    private static func validateIndex(_ originalIndex: Data?, in directory: ModelDirectory, catalog: [ModelCatalogEntry]) throws -> StartupIndex {
        var disk: DiskState
        if let originalIndex {
            do {
                disk = try Self.decodeForStartup(DiskState.self, from: originalIndex)
                guard [1, 2].contains(disk.schemaVersion), Set(disk.records.map(\.record.id)).count == disk.records.count else {
                    throw Self.invalidIndex
                }
            } catch {
                // A future version can also change the record shapes. Only
                // reparse the header on failure, using the same pinned bytes.
                struct Header: Decodable { let schemaVersion: Int }
                if let header = try? JSONDecoder().decode(Header.self, from: originalIndex), header.schemaVersion > 2 {
                    throw ModelLibraryError.integrity("Unsupported model library schema.", presentationCode: "model.library.indexNewer")
                }
                throw error
            }
        } else { disk = DiskState() }
        // A local publication survives an index-write failure. Recover only the
        // exact library-owned journal, never scan/adopt arbitrary model folders.
        if try Self.exists("local-publication.json", in: directory) {
            let pending = try Self.decodeForStartup(LocalPublication.self, from: directory.read("local-publication.json", maximum: 32 * 1024 * 1024)).record
            guard pending.record.storage == .managed, pending.publicationRoot != nil else {
                throw ModelLibraryError.integrity("Invalid local model publication recovery record.", presentationCode: "model.failure.localRecoveryInvalid")
            }
            if !disk.records.contains(where: { $0.record.id == pending.record.id }) { disk.records.append(pending) }
        }
        // A pending external publication is a single known inventory item. Its
        // unavailable destination must not prevent unrelated inventory from opening.
        var pendingPreparedID: ModelID?
        if try Self.exists("prepared-publication.json", in: directory) {
            let pending = try Self.decodeForStartup(PreparedPublication.self,
                from: directory.read("prepared-publication.json", maximum: 32 * 1024 * 1024))
            guard pending.record.record.storage == .external, pending.record.publicationRoot != nil,
                  pending.record.control?.role == .execution else { throw ModelLibraryError.integrity("Invalid prepared publication recovery record.", presentationCode: "model.failure.preparedRecoveryInvalid") }
            pendingPreparedID = pending.record.record.id
            if !disk.records.contains(where: { $0.record.id == pendingPreparedID }) { disk.records.append(pending.record) }
        }
        var migratedWanIDs = Set<ModelID>()
        var correctedACESourceIDs = Set<ModelID>()
        var updatedACEInventory = false
        for index in disk.records.indices {
            let value = disk.records[index]
            guard let current = catalog.first(where: { $0.id == value.record.catalogID }), current.revision == value.record.revision else {
                throw ModelLibraryError.integrity("模型索引与固定目录不一致。", presentationCode: "model.failure.modelIndexMismatch")
            }
            let legacy = try Self.legacyACEInventory(value, current: current)
            let entry = legacy ?? current
            guard value.files.allSatisfy({ path, progress in entry.files.contains { $0.path == path && progress.completed <= $0.size } }) else {
                throw ModelLibraryError.integrity("模型索引与固定目录不一致。", presentationCode: "model.failure.modelIndexMismatch")
            }
            let identity = try Self.recipeIdentity(current)
            if value.record.storage == .foreignLibrary || value.foreignGrant != nil || value.control?.origin == .foreignLibrary {
                guard value.record.storage == .foreignLibrary, value.control?.origin == .foreignLibrary,
                      let grant = value.foreignGrant, grant.owner != disk.libraryID,
                      UUID(uuidString: grant.installationName) != nil, !grant.bookmark.isEmpty,
                      value.bookmark == nil, value.record.directory?.lastPathComponent == grant.installationName,
                      value.verifiedRoot != nil, value.verifiedDirectories != nil,
                      Set(value.verifiedFiles.keys) == Set(entry.files.map(\.path)),
                      (value.recipeIdentity == identity || legacy != nil), value.record.state == .installed,
                      value.control?.role == .original, value.control?.fileState == .verified,
                      value.control?.executionCopyID == nil, value.control?.executionRevision == nil,
                      value.deletion == nil, value.control?.downloadOwner == nil,
                      disk.downloads?.contains(where: { $0.resourceID.modelID == value.record.id }) != true else {
                    throw ModelLibraryError.integrity("Invalid library reference.", presentationCode: "model.failure.libraryIndexInvalid")
                }
            }
            if let recorded = value.recipeIdentity {
                if recorded != identity {
                    if try legacy != nil || Self.isACESourceCorrection(from: recorded, to: current) {
                        if legacy != nil {
                            updatedACEInventory = true
                            if !Self.ownsLegacyACECode(value) {
                                disk.records[index].record = value.record.replacingTotalBytes(current.totalBytes)
                            }
                        }
                        correctedACESourceIDs.insert(value.record.id)
                        disk.records[index].precedingRecipeIdentity = recorded
                        disk.records[index].recipeIdentity = identity
                    } else {
                    guard try Self.isWanTokenizerUpgrade(from: recorded, to: entry) else {
                        throw ModelLibraryError.integrity("固定下载配方已改变；保留已有文件，拒绝混合断点。", presentationCode: "model.failure.downloadRecipeChanged")
                    }
                    migratedWanIDs.insert(value.record.id)
                    disk.records[index].precedingRecipeIdentity = recorded
                    disk.records[index].recipeIdentity = identity
                    disk.records[index].needsWanTokenizerUpgrade = true
                    disk.records[index].control = value.control ?? .init(fileState: .partial, origin: .legacy)
                    if value.deletion == nil, ![.deleted, .deleting].contains(value.control?.fileState) {
                        if value.control?.role != .execution {
                            disk.records[index].record = value.record.replacingTotalBytes(entry.totalBytes)
                        }
                        disk.records[index].record.state = .paused
                        disk.records[index].record.error = value.record.error
                        disk.records[index].record.errorCode = value.record.errorCode; disk.records[index].record.errorArguments = value.record.errorArguments
                        disk.records[index].control?.fileState = .partial
                        disk.records[index].control?.requiresTokenizerUpgrade = true
                    }
                    }
                }
            } else {
                // v1 persisted only Klein's fixed single-repository SHA-256 recipe.
                guard let legacy = try? ModelCatalog.flux2(), entry.id == ModelCatalog.flux2ID,
                      entry.repository == "mzbac/FLUX.2-klein-4B-q8",
                      entry.revision == "ef52ee019fd1d0e75ae4deb40476ba65989716d7",
                      entry.files == legacy.files,
                      entry.files.allSatisfy({ $0.digestAlgorithm == .sha256 && $0.sourceRepository == nil && $0.sourceRevision == nil && $0.remotePath == nil }) else {
                    throw ModelLibraryError.integrity("旧索引缺少下载配方身份，拒绝恢复。", presentationCode: "model.failure.legacyRecipeIdentityMissing")
                }
                disk.records[index].recipeIdentity = identity
            }
            if disk.records[index].control == nil {
                let complete = [.installed, .preparationRequired].contains(value.record.state)
                disk.records[index].control = .init(fileState: complete ? .verified : .partial,
                    origin: value.record.storage == .external ? .local : .legacy)
            }
            disk.records[index].record.activeLeaseCount = 0
            if !migratedWanIDs.contains(value.record.id), [.queued, .downloading, .pausing, .verifying, .publishing].contains(value.record.state) {
                disk.records[index].record.state = .paused
                disk.records[index].record.error = "上次操作中断；请点击继续，不会自动恢复下载。"; disk.records[index].record.errorCode = "model.failure.previousOperationInterrupted"
            }
        }
        disk.downloads = disk.downloads ?? []
        guard Set(disk.downloads!.map(\.id)).count == disk.downloads!.count else {
            throw ModelLibraryError.integrity("下载任务身份重复。", presentationCode: "model.failure.duplicateDownloadIdentity")
        }
        for index in disk.downloads!.indices {
            var task = disk.downloads![index]
            if task.preparationRunning == true {
                task.preparationRunning = false
                task.postActionError = "Model preparation is awaiting recovery."
                task.postActionErrorCode = "model.failure.preparationRecoveryPending"
            }
            guard let resourceIndex = disk.records.firstIndex(where: { $0.record.id == task.resourceID.modelID }) else {
                throw Self.missingRecord
            }
            let resource = disk.records[resourceIndex]
            // A journal may have persisted the upgraded resource before the
            // download queue was rewritten. Resume that exact migration only.
            let oldACE: ModelCatalogEntry?
            if resource.record.catalogID == ModelACEPreparation.catalogID, task.recipeIdentity != resource.recipeIdentity {
                guard let current = catalog.first(where: { $0.id == resource.record.catalogID }) else { throw Self.invalidIndex }
                oldACE = try Self.legacyACEInventory(resource, current: current)
            } else { oldACE = nil }
            if migratedWanIDs.contains(task.resourceID.modelID) || correctedACESourceIDs.contains(task.resourceID.modelID) || oldACE != nil,
               task.recipeIdentity == resource.precedingRecipeIdentity,
               !task.state.isTerminal, let recipe = resource.recipeIdentity {
                task = task.upgradingRecipe(recipe); task.state = .paused
                disk.downloads![index] = task
                disk.records[resourceIndex].control?.downloadOwner = .init(task)
                disk.revision &+= 1
            }
            // A terminal receipt can still predate the companion URL correction.
            let historicalACE = try oldACE.map { old in
                try task.state.isTerminal && resource.precedingRecipeIdentity == Self.recipeIdentity(old)
                    && task.recipeIdentity == Self.recipeIdentity(Self.legacyACESourceEntry(old))
            } ?? false
            guard task.catalogID == resource.record.catalogID,
                  task.recipeIdentity == resource.recipeIdentity || (task.state.isTerminal && task.recipeIdentity == resource.precedingRecipeIdentity) || historicalACE,
                  task.attempts >= 0, (0...3).contains(task.automaticRetries) else {
                throw ModelLibraryError.integrity("下载任务与资源配方不符。", presentationCode: "model.failure.downloadResourceRecipeMismatch")
            }
            disk.downloads![index] = task
            if task.state.isActive { disk.downloads![index].state = .queued }
        }
        // Legacy unfinished requests still own their work. Terminal-only history
        // cannot prove which attempt last handled the files, so remains unknown.
        for index in disk.records.indices {
            let tasks = disk.downloads!.filter { $0.resourceID.modelID == disk.records[index].record.id && !$0.state.isTerminal }
            guard tasks.count <= 1 else { throw ModelLibraryError.integrity("同一文件存在多个未结束的下载任务。", presentationCode: "model.failure.multipleActiveDownloads") }
            if let task = tasks.first {
                if let owner = disk.records[index].control?.downloadOwner {
                    guard owner.matches(task) else { throw Self.invalidIndex }
                } else { disk.records[index].control?.downloadOwner = .init(task) }
            }
        }
        return StartupIndex(state: disk, original: originalIndex, pendingPreparedID: pendingPreparedID,
                            correctedACESources: !correctedACESourceIDs.isEmpty, updatedACEInventory: updatedACEInventory,
                            migratedWan: !migratedWanIDs.isEmpty)
    }

    // One owner, no lifecycle timer. Subscription and initial memory snapshot are
    // installed in the same actor turn. A bounded newest buffer preserves current
    // terminal state even when a consumer is busy reconciling a previous update.
    private var observers: [UUID: AsyncStream<ModelLibrarySnapshot>.Continuation] = [:]
    private var publication: Task<Void, Never>?
    private var publicationIsUrgent = false
    private var progressMutation = false
    private var lastPublished: ModelLibrarySnapshot?
    private var availabilityCheck: Task<ModelLibrarySnapshot, Never>?
    private var requestedChecks: Set<ModelID> = []
    private var checkAll = false
    // Internal, constant-size counters for targeted regression tests (no logging).
    private(set) var statePublicationCount = 0
    private(set) var availabilityCheckCount = 0
    var observationCount: Int { observers.count }

    public func changes() -> AsyncStream<ModelLibrarySnapshot> {
        let id = UUID()
        let pair = AsyncStream<ModelLibrarySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        pair.continuation.yield(snapshot())
        return pair.stream
    }
    private func removeObserver(_ id: UUID) {
        observers[id] = nil
        if observers.isEmpty {
            publication?.cancel(); publication = nil; publicationIsUrgent = false; lastPublished = nil
        }
    }
    private func stateDidChange(urgent: Bool = false) {
        guard !observers.isEmpty else { return }
        let immediate = urgent || !progressMutation
        if publication != nil {
            guard immediate && !publicationIsUrgent else { return }
            publication?.cancel()
        }
        publicationIsUrgent = immediate
        publication = Task { [weak self] in
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await self?.publishState()
        }
    }
    private func publishState() {
        publication = nil; publicationIsUrgent = false
        let current = snapshot()
        guard current != lastPublished else { return }
        lastPublished = current; statePublicationCount += 1
        for observer in observers.values { observer.yield(current) }
    }

    /// Explicit display availability check. Concurrent requests merge their exact
    /// resource scope before one actor-isolated pass. The pass has no suspension:
    /// root/record replacement cannot interleave or accept a stale result. Admission
    /// (resolve/acquire/register/delete) retains its stronger, independent checks.
    public func noteVolumeDisconnected(_ volume: URL) {
        let prefix = volume.standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
        for index in disk.records.indices {
            guard let path = disk.records[index].record.directory?.standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                  (path + "/").hasPrefix(prefix) else { continue }
            disk.records[index].record.locationIssue = .offlineDrive
            disk.records[index].record.availability = .unavailable
            disk.revision &+= 1
        }
    }
    public func checkAvailability(ids: Set<ModelID>? = nil) async -> ModelLibrarySnapshot {
        // An empty scope can join real work, but must never schedule an empty scan.
        if ids?.isEmpty == true && availabilityCheck == nil { return snapshot() }
        if let ids { requestedChecks.formUnion(ids) } else { checkAll = true }
        if let availabilityCheck { return await availabilityCheck.value }
        let task = Task { [weak self] in
            await Task.yield()
            guard let self else { preconditionFailure("Model library released during an owned check") }
            return await self.performAvailabilityCheck()
        }
        availabilityCheck = task
        return await task.value
    }
    private func performAvailabilityCheck() -> ModelLibrarySnapshot {
        let ids: Set<ModelID>? = checkAll ? nil : requestedChecks
        requestedChecks.removeAll(); checkAll = false
        checkAvailabilityNow(ids: ids)
        availabilityCheck = nil
        return snapshot()
    }
    private func checkAvailabilityNow(ids: Set<ModelID>?) {
        availabilityCheckCount += 1
        for index in disk.records.indices {
            let stored = disk.records[index]
            guard ids == nil || ids!.contains(stored.record.id) else { continue }
            var availability = stored.record.availability
            var location = stored.record.directory
            var fileFailure: Int32?
            var foreignBusy = false
            // Viewing never hashes files, adopts legacy identities, or mutates registration.
            // Full required-tree verification stays at explicit admission/verification.
            if stored.control?.fileState == .deleted || stored.deletion != nil { availability = .unavailable }
            else if stored.record.storage == .managed {
                do {
                    guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库不可用。", presentationCode: "model.failure.libraryUnavailable") }
                    try validateManagedRoot(root); availability = .available
                    if let expected = stored.verifiedRoot {
                        let directory = try root.child("Installations/" + stored.record.id.description)
                        guard expected.sameNode(directory.identity) else { throw ModelLibraryError.integrity("模型位置已改变。", presentationCode: "model.failure.modelLocationChanged") }
                        guard try stored.verifiedFiles.allSatisfy({ try directory.fileIdentity($0.key) == $0.value }) else {
                            throw ModelLibraryError.integrity("已知模型文件改变。", presentationCode: "model.failure.knownModelFileChanged")
                        }
                        location = directory.url
                    }
                } catch {
                    availability = .unavailable
                    if case ModelLibraryError.fileAccess(_, let code, _, _) = error { fileFailure = code }
                }
            } else if stored.record.storage == .foreignLibrary {
                do {
                    _ = try openForeignRecord(stored)
                    availability = .available
                } catch {
                    availability = .unavailable
                    if case ModelLibraryError.busy = error { foreignBusy = true }
                    if case ModelLibraryError.fileAccess(_, let code, _, _) = error { fileFailure = code }
                }
            } else if let scope = externalScopes[stored.record.id] {
                do {
                    let directory = try ModelDirectory(scope.url)
                    try requireExternalLocation(directory)
                    if let expected = stored.verifiedRoot, !expected.sameNode(directory.identity) {
                        throw ModelLibraryError.integrity("模型位置已改变。", presentationCode: "model.failure.modelLocationChanged")
                    }
                    if !stored.verifiedFiles.isEmpty {
                        let current = try directory.requiredTree(paths: Set(stored.verifiedFiles.keys))
                        guard current.files == stored.verifiedFiles,
                              stored.verifiedDirectories == nil || current.directories == stored.verifiedDirectories else {
                            throw ModelLibraryError.integrity("已知模型文件或父目录改变。", presentationCode: "model.failure.knownModelParentChanged")
                        }
                    }
                    location = scope.url; availability = .available
                } catch {
                    availability = .unavailable
                    if case ModelLibraryError.fileAccess(_, let code, _, _) = error { fileFailure = code }
                }
            } else { availability = .needsAuthorization }
            let locationIssue: ModelLocationIssue?
            if availability == .available || foreignBusy { locationIssue = nil }
            else if availability == .needsAuthorization { locationIssue = .fileAuthorization }
            else if stored.record.locationIssue == .offlineDrive { locationIssue = .offlineDrive }
            else if fileFailure == ENOENT { locationIssue = .missingFiles }
            else if fileFailure == EACCES || fileFailure == EPERM { locationIssue = .fileAuthorization }
            else if stored.record.storage == .foreignLibrary { locationIssue = .recordChanged }
            else if let path = location?.path ?? stored.record.directory?.path {
                var info = stat()
                if lstat(path, &info) != 0 {
                    locationIssue = errno == ENOENT ? .missingFiles : ([EACCES, EPERM].contains(errno) ? .fileAuthorization : .recordChanged)
                } else { locationIssue = .recordChanged }
            } else { locationIssue = .recordChanged }
            if locationIssue != stored.record.locationIssue { disk.records[index].record.locationIssue = locationIssue; disk.revision &+= 1 }
            if availability != stored.record.availability || location != stored.record.directory {
                disk.records[index].record.availability = availability
                disk.records[index].record.directory = location
                disk.revision &+= 1
            }
        }
    }

    private static var defaultDownloadRoot: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    public func storageStatus() -> ModelStorageStatus {
        storageStatus(defaultRoot: Self.defaultDownloadRoot)
    }

    // Only the confirmation path may create missing directories. Traverse by
    // descriptor so an inaccessible component or symlink is never treated as absent.
    private func downloadAncestor(_ url: URL) throws -> (ModelDirectory, [String]) {
        var parent = url, remainder: [String] = []
        while true {
            do { return (try ModelDirectory(parent), remainder) }
            catch ModelLibraryError.fileAccess(_, let code, _, _) where code == ENOENT && parent.path != "/" {
                remainder.insert(parent.lastPathComponent, at: 0)
                parent.deleteLastPathComponent()
            }
        }
    }

    func storageStatus(defaultRoot: URL) -> ModelStorageStatus {
        guard indexFailure == nil else {
            return .init(state: .disconnected, rootURL: nil, connectedRootID: nil, external: [], foreign: [],
                         downloadURL: nil, volumeName: nil, volumeUUID: nil, capacitySource: nil, availableBytes: nil,
                         spaceIssue: .inaccessible, sourceIdentity: nil)
        }
        let configured = rootScope?.url ?? disk.rootURL
        var external: [ModelStorageStatus.Reference] = [], foreign: [ModelStorageStatus.Reference] = []
        for stored in disk.records where stored.control?.fileState != .deleted &&
            stored.deletion == nil && stored.record.storage != .managed {
            // A prepared pack registered in place is its own external source.
            // Exclude derived children and unregistered sources of managed copies.
            if stored.control?.role == .execution {
                guard stored.record.storage == .external, stored.control?.parentResourceID == nil,
                      stored.record.registrationState == .registered else { continue }
            }
            let bookmark = stored.foreignGrant?.bookmark ?? stored.bookmark
            let info = bookmark.flatMap { NSURL.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey], fromBookmarkData: $0) }
            let reference = ModelStorageStatus.Reference(id: stored.record.id,
                volumeUUID: stored.foreignGrant?.volumeUUID ?? (info?[.volumeUUIDStringKey] as? String),
                volumeName: info?[.volumeNameKey] as? String)
            if stored.record.storage == .foreignLibrary { foreign.append(reference) }
            else { external.append(reference) }
        }
        var state: ModelStorageStatus.State = .unconfigured
        var target: URL? = defaultRoot
        var source: ModelDirectory?
        if configured != nil || disk.rootBookmark != nil || libraryRoot != nil {
            if let root = libraryRoot, (try? validateManagedRoot(root)) != nil {
                source = root
                target = configured
                state = .connected
            } else {
                state = .disconnected
                target = nil
            }
        } else {
            source = try? downloadAncestor(defaultRoot).0
        }
        let values = try? source?.url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey])
        var bytes: UInt64?
        var info = statvfs()
        if let source, fstatvfs(source.descriptor, &info) == 0 {
            let estimate = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_frsize))
            if !estimate.overflow { bytes = availableBytesOverride ?? estimate.partialValue }
        }
        let issue: ModelStorageStatus.SpaceIssue? = state == .disconnected ? .disconnected :
            (source == nil ? .inaccessible : (bytes == nil ? .unavailable : nil))
        return .init(state: state, rootURL: configured, connectedRootID: state == .connected ? connectionID : nil,
            external: external, foreign: foreign, downloadURL: target, volumeName: values?.volumeName,
            volumeUUID: values?.volumeUUIDString, capacitySource: source?.url, availableBytes: bytes,
            spaceIssue: issue, sourceIdentity: source?.identity)
    }

    public func configureDefaultDownloadRoot(matching proposal: ModelStorageStatus) throws {
        try configureDefaultDownloadRoot(matching: proposal, defaultRoot: Self.defaultDownloadRoot)
    }

    func configureDefaultDownloadRoot(matching proposal: ModelStorageStatus, defaultRoot: URL) throws {
        try requireAdmission()
        guard proposal.state == .unconfigured, proposal.sameTarget(as: storageStatus(defaultRoot: defaultRoot)) else {
            throw ModelLibraryError.libraryLocationRequired
        }
        let (parent, missing) = try downloadAncestor(defaultRoot)
        guard let original = proposal.sourceIdentity, parent.identity.sameNode(original) else { throw ModelLibraryError.libraryLocationRequired }
        let selected = try missing.isEmpty ? parent : parent.child(missing.joined(separator: "/"), create: true)
        try selected.validateLocation()
        try configureRoot(at: selected.url, initialPreparationSource: nil, expectedIdentity: selected.identity)
    }

    /// Memory only; never walks directories or checks file identities.
    public func snapshot() -> ModelLibrarySnapshot {
        let leaseCounts = Dictionary(grouping: leases.values, by: \.modelID).mapValues(\.count)
        let records = disk.records.map { stored -> ModelRecord in
            var record = stored.record
            if let pending = preparedRecoveryIssue, pending.id == record.id {
                record.availability = .unavailable; record.registrationState = .unregistered
                record.error = pending.message; record.errorCode = pending.code; record.errorArguments = pending.arguments
            }
            if let pending = aceModelRecoveryIssue(record.id) {
                record.availability = .unavailable; record.locationIssue = nil
                record.error = pending.reason; record.errorCode = pending.code; record.errorArguments = pending.arguments
            }
            record.activeLeaseCount = leaseCounts[record.id, default: 0]
            if record.storage == .managed, stored.control?.fileState == .partial,
               stored.verifiedRoot == nil, let selectedRoot = disk.rootURL {
                // A root attachment's future Installations path is not a published
                // resource. Projection uses the existing ownership ledger, no I/O.
                record.directory = selectedRoot.appendingPathComponent(".d-model-library/Staging/" + record.id.description + "/Content")
            }
            return record
        }
        return .init(revision: disk.revision, rootURL: rootScope?.url ?? disk.rootURL,
                     connectedRootID: libraryRoot.flatMap { root in (try? validateManagedRoot(root)) == nil ? nil : connectionID }, catalog: catalog,
                     records: records, downloadCredentialConnected: disk.downloadCredentialBookmark != nil || disk.downloadCredentialAccount != nil || inlineDownloadCredential != nil,
                     copyProgress: currentCopy,
                     resources: zip(records, disk.records).map { .init(record: $0.0, control: $0.1.control ?? .init(fileState: .unchecked, origin: .local)) },
                     downloads: disk.downloads ?? [], queueState: disk.queueState ?? .waitingForResume, queueError: queueError, queueErrorCode: queueErrorCode, queueErrorArguments: queueErrorArguments,
                     aceRecoveryIssue: aceLibraryRecoveryIssue,
                     aceRecoveryRecord: aceLibraryRecoveryName.flatMap(aceRecoveryRecord),
                     aceRecoveryModelIDs: Set(aceRecoveryFailures.values.filter { !$0.committed }.compactMap(\.owner)),
                     aceFinalizationIssues: aceFinalizationIssues)
    }

    // Replacing one connected token with another must invalidate access checks.
    public private(set) var downloadCredentialVersion = UUID()

    private func checkCredentialVersion(_ expected: UUID?) throws {
        if let expected, expected != downloadCredentialVersion {
            throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadSelectionChanged")
        }
    }

    public func checkDownloadAccess(taskID: UUID, expected: DownloadCommand? = nil, credentialVersion: UUID? = nil) async throws {
        try validateDownloadCommand(taskID, expected)
        try requireAdmission()
        guard let task = disk.downloads?.first(where: { $0.id == taskID }),
              let entry = catalog.first(where: { $0.id == task.catalogID }), !entry.files.isEmpty, sourceBaseURL == nil else {
            throw ModelLibraryError.accessDenied("当前任务没有可核对的固定模型来源。", presentationCode: "model.failure.taskModelOriginMissing")
        }
        let command = DownloadCommand(task)
        try validateDownloadCommand(taskID, command)
        do {
            try await checkCatalogAccess(catalogID: entry.id, credentialVersion: credentialVersion)
        } catch {
            guard (try? validateDownloadCommand(taskID, command)) != nil else { throw CancellationError() }
            throw error
        }
        try validateDownloadCommand(taskID, command)
    }

    /// Explicit access recheck before enqueue. Never called by rendering or progress projection.
    public func checkCatalogAccess(catalogID: String, credentialVersion: UUID? = nil) async throws {
        try checkCredentialVersion(credentialVersion)
        let version = downloadCredentialVersion
        try requireAdmission()
        try requireOffered(catalogID)
        let entry = try catalogEntry(catalogID)
        guard !entry.files.isEmpty, sourceBaseURL == nil else { throw ModelLibraryError.accessDenied("当前配置没有可核对的固定模型来源。", presentationCode: "model.failure.configurationModelOriginMissing") }
        let intent = credentialIntent, credential = downloadCredential
        let groups = Dictionary(grouping: entry.files) { ($0.source?.rawValue ?? "huggingFace") + ":" + ($0.sourceRepository ?? entry.repository) + "@" + ($0.sourceRevision ?? entry.revision) }
        for key in groups.keys.sorted() {
            guard let file = groups[key]?.max(by: { $0.size < $1.size }) else { continue }
            do {
                try await ModelSourceAccessProbe.check(sourceURL(entry: entry, file: file, start: 0), credential: file.source == .githubRaw ? nil : credential)
            } catch {
                guard intent == credentialIntent, version == downloadCredentialVersion else { throw CancellationError() }
                throw error
            }
            try Task.checkCancellation(); try requireAdmission()
            guard intent == credentialIntent, version == downloadCredentialVersion,
                  try catalogEntry(catalogID) == entry else { throw CancellationError() }
        }
    }

    public func connectDownloadToken(_ token: String, saveToKeychain: Bool) async throws {
        try requireAdmission(); try requireIdleWorker()
        let token = try ModelDownloadCredential.validated(token)
        let intent = UUID(); credentialIntent = intent
        try await credentialServices.validate(token)
        try Task.checkCancellation(); try requireAdmission(); try requireIdleWorker()
        guard credentialIntent == intent else { throw CancellationError() }
        let account = saveToKeychain ? credentialSlots.first(where: { $0 != disk.downloadCredentialAccount }) : nil
        if let account {
            // Fixed two slots make even a failed rollback cleanup discoverable
            // after reopening, without scanning credentials or storing tokens.
            try credentialServices.remove(account)
            try credentialServices.insert(token, account)
        }
        do { try replaceDownloadCredential(bookmark: nil, account: account, inline: account == nil ? try ModelDownloadCredential(token: token) : nil) }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            // A cleanup error after publication must never delete the current token.
            if disk.downloadCredentialAccount == account, account != nil { throw error }
            if let account {
                do { try credentialServices.remove(account) }
                catch let cleanup {
                    throw ModelLibraryError.unavailable(error.localizedDescription + "\n" + cleanup.localizedDescription)
                }
            }
            throw error
        }
    }
    private var credentialSlots: [String] { [0, 1].map { disk.libraryID.uuidString.lowercased() + ".download-token.\($0)" } }
    private func clearInactiveCredentials(previous: String? = nil) throws {
        let accounts = Set(credentialSlots + (previous.map { [$0] } ?? []))
        for account in accounts.sorted() where account != disk.downloadCredentialAccount { try credentialServices.remove(account) }
    }
    public func connectDownloadCredential(at selected: URL) throws {
        try Task.checkCancellation(); try requireAdmission(); try requireIdleWorker()
        let credential = try ModelDownloadCredential.choose(selected)
        _ = try credential.token()
        credentialIntent = UUID()
        try replaceDownloadCredential(bookmark: credential.bookmark, account: nil, inline: nil)
    }
    public func disconnectDownloadCredential() throws {
        try Task.checkCancellation(); try requireAdmission(); try requireIdleWorker()
        credentialIntent = UUID()
        try replaceDownloadCredential(bookmark: nil, account: nil, inline: nil)
    }
    private func replaceDownloadCredential(bookmark: Data?, account: String?, inline: ModelDownloadCredential?) throws {
        let oldDisk = disk, oldAccount = disk.downloadCredentialAccount, oldInline = inlineDownloadCredential
        downloadCredentialVersion = UUID()
        disk.downloadCredentialBookmark = bookmark; disk.downloadCredentialAccount = account; inlineDownloadCredential = inline
        disk.revision &+= 1
        do { try persist() }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error {
                // The new reference is already durable. Keep both fixed slots
                // until a later explicit connection/removal retries cleanup.
                throw error
            }
            disk = oldDisk; inlineDownloadCredential = oldInline; throw error
        }
        try clearInactiveCredentials(previous: oldAccount)
    }
    private var downloadCredential: ModelDownloadCredential? {
        if let inlineDownloadCredential { return inlineDownloadCredential }
        if let account = disk.downloadCredentialAccount { return .init(keychainAccount: account, read: credentialServices.read) }
        return disk.downloadCredentialBookmark.map { .init(bookmark: $0) }
    }

    public func configureRoot(at selected: URL) throws {
        try configureRoot(at: selected, initialPreparationSource: nil)
    }
    private func configureRoot(at selected: URL, initialPreparationSource: ModelID?, expectedIdentity: ModelFileIdentity? = nil) throws {
        try requireAdmission()
        // A first destination does not move any managed bytes. Only the source
        // held by this explicit preparation proposal may remain in use.
        let firstPreparation = initialPreparationSource.map { source in
            libraryRoot == nil && disk.rootURL == nil && disk.rootBookmark == nil &&
            !disk.records.contains(where: { $0.record.storage == .managed }) &&
            leases.values.allSatisfy { $0.modelID == source }
        } ?? false
        guard localAddition == nil, workers.isEmpty, preparationJobs.isEmpty, copyJob == nil, acePreparationJob == nil,
              cleanupReservations.isEmpty, leases.isEmpty || firstPreparation else { throw ModelLibraryError.busy("模型正在下载、校验或用于任务；请等待结束后更换模型库位置。", presentationCode: "model.failure.libraryLocationBusy") }
        let scope = try ModelScopedLocation(selected)
        let hasManaged = disk.records.contains { $0.record.storage == .managed }
        let candidate = try ModelDirectory(scope.url)
        if let expectedIdentity, !candidate.identity.sameNode(expectedIdentity) { throw ModelLibraryError.libraryLocationRequired }
        if hasManaged, !(try Self.exists(".d-model-library/owner.json", in: candidate)) {
            throw ModelLibraryError.busy("已有受管理模型。当前仅支持原模型库在同一磁盘卷内移动；请选择包含原模型库的位置，不会接管跨卷复制的内容。", presentationCode: "model.failure.managedLibraryMoveOnly")
        }
        let previousDisk = disk, previousRoot = libraryRoot, previousScope = rootScope, previousLock = libraryLock, previousConnection = connectionID
        do {
            try attachRoot(scope, create: !hasManaged, allowRemountRecovery: true, expectedIdentity: candidate.identity)
            checkAvailabilityNow(ids: Set(disk.records.filter { $0.record.storage == .managed }.map { $0.record.id }))
            try persist()
        }
        catch {
            // A published index is authoritative even when the directory sync failed.
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk = previousDisk; libraryRoot = previousRoot; rootScope = previousScope; libraryLock = previousLock; connectionID = previousConnection
            throw error
        }
    }

    /// Compatibility entry point for existing explicit install-and-register callers.
    public func install(catalogID: String = ModelCatalog.flux2ID) throws -> ModelID {
        try requireOffered(catalogID)
        if let existing = disk.records.first(where: { $0.record.catalogID == catalogID && $0.record.storage == .managed && $0.control?.fileState == .verified && $0.deletion == nil }) {
            try requireACERecovery(for: existing.record.id)
            if existing.record.state == .installed { try registerResource(.init(rawValue: existing.record.id.rawValue)) }
            return existing.record.id
        }
        return try enqueueDownloads([catalogID], postAction: .register)[0].resourceID.modelID
    }

    public func pause(_ id: ModelID) async throws {
        try requireAdmission()
        if let task = downloadForResource(id), !task.state.isTerminal {
            try await pauseDownload(task.id); return
        }
        guard let worker = workers[id] else { return }
        setState(id, .pausing)
        worker.cancel()
        var persistenceFailure: (any Error)?
        do { try persist() } catch { persistenceFailure = error }
        await worker.value
        if let persistenceFailure { throw persistenceFailure }
    }
    public func resume(_ id: ModelID) throws {
        try requireAdmission()
        try requireOffered(stored(id).record.catalogID)
        try requireACERecovery(for: id)
        if try stored(id).record.storage == .managed {
            _ = try continuePartial(.init(rawValue: id.rawValue), postAction: .register); return
        }
        try requireIdleWorker()
        let value = try stored(id)
        guard value.record.state != .installed && value.record.state != .preparationRequired else { return }
        if value.record.storage == .external {
            guard let scope = externalScopes[id] else { throw ModelLibraryError.unavailable("请重新授权模型文件夹。", presentationCode: "model.failure.modelFolderAuthorizationRequired") }
            launchVerification(id, scope: scope)
        } else {
            guard libraryRoot != nil else { throw ModelLibraryError.unavailable("模型库磁盘不可用，请重新定位。", presentationCode: "model.failure.libraryDriveRelocationRequired") }
            setState(id, .queued); try persist(); launchInstallation(id)
        }
    }
    public func retry(_ id: ModelID) throws { try resume(id) }

    private func checkRestartDeadline(_ id: ModelID) throws {
        let resourceDeadline = try stored(id).control?.retryNotBefore
        let taskDeadline = downloadForResource(id)?.earliestRetry
        if let deadline = [resourceDeadline, taskDeadline].compactMap({ $0 }).max(), deadline > now() {
            throw ModelLibraryError.busy("来源要求等待至 \(deadline.formatted()) 后再试。",
                presentationCode: "model.failure.sourceRetryDeadline", arguments: ["date": deadline.formatted()])
        }
    }

    public func restart(_ id: ModelID, resumeQueue: Bool = true) async throws {
        try requireAdmission()
        try requireOffered(stored(id).record.catalogID)
        guard !cleanupReservations.contains(id), !leases.values.contains(where: { $0.modelID == id }) else { throw ModelLibraryError.busy("该模型仍用于任务，不能重新安装。", presentationCode: "model.failure.modelReinstallBusy") }
        try checkRestartDeadline(id)
        if workers[id] != nil { try await pause(id) }
        try requireIdleWorker()
        try checkRestartDeadline(id)
        try requireACERecovery(for: id)
        let value = try stored(id)
        guard value.record.storage == .managed,
              value.record.state != .installed && value.record.state != .preparationRequired else {
            throw ModelLibraryError.busy("仅未完成的受管理安装可以重新开始。", presentationCode: "model.failure.installationRestartUnsupported")
        }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库不可用。", presentationCode: "model.failure.libraryUnavailable") }
        guard !(try Self.exists("Installations/" + id.description, in: root)) else {
            throw ModelLibraryError.busy("该安装已有发布目录，请继续完整校验或处理移除错误；不会重新下载并遗忘原目录。", presentationCode: "model.failure.publishedInstallationRetained")
        }
        let content = try stagingContent(id, create: true)
        let actual = try content.entries(expectedPaths: Set(try entry(for: id).files.map(\.path)))
        for (path, identity) in actual {
            guard value.files[path]?.identity.sameNode(identity) == true else {
                throw ModelLibraryError.unsafePath("暂存目录包含未知文件，未清理；请检查该模型的暂存目录。", presentationCode: "model.failure.unknownStagingRetained")
            }
        }
        // Redownloading changes bytes, not the user's registration intent.
        // If history was cleared, conservatively default to files-only.
        let prior = downloadForResource(id)
        let postAction = prior?.postAction ?? .filesOnly
        let recipe = try entry(for: id)
        let prepare = prior?.hasPreparationConsent == true || (postAction == .register && ModelACEPreparation.supports(recipe))
        let extra = prepare ? recipe.additionalPreparationBytes ?? 0 : 0
        let needed = try addingBytes(remainingDownload(value, entry: recipe), extra)
        try requireSpace(addingBytes(needed, reservedDownloadBytes(excluding: prior?.id)))
        try content.removeKnownFiles(actual)
        mutate(id) { $0.files = [:]; $0.record.downloadedBytes = 0; $0.publicationRoot = nil }
        try persist()
        _ = try continuePartial(.init(rawValue: id.rawValue), postAction: postAction, resumeQueue: resumeQueue)
    }

    public func registerExisting(at selected: URL, catalogID: String = ModelCatalog.flux2ID,
                                 storage: ModelStorageKind = .external) async throws -> ModelID {
        guard storage != .foreignLibrary else { throw ModelLibraryError.unsupportedLocalFiles }
        let sourceID = try await registerExternal(at: selected, catalogID: catalogID)
        return storage == .managed ? try await copyExistingToLibrary(sourceID) : sourceID
    }

    private func registerExternal(at selected: URL, catalogID: String, additionOwner: UUID? = nil,
                                  selection: ModelLocalFileSelection? = nil) async throws -> ModelID {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner)
        try requireOffered(catalogID)
        let entry = try catalogEntry(catalogID)
        let scope = try ModelScopedLocation(selected, readOnly: true)
        let directory = try ModelDirectory(scope.url)
        try requireExternalLocation(directory)
        try selection?.validateOriginal(in: directory)
        try checkACESelection(directory)
        guard !disk.records.contains(where: { $0.record.storage == .managed &&
            $0.verifiedRoot?.sameNode(directory.identity) == true }) else {
            throw ModelLibraryError.busy("所选目录已属于 D 管理的安装，请使用现有记录。", presentationCode: "model.failure.managedSelectionExists")
        }
        if let existing = disk.records.first(where: { $0.record.catalogID == catalogID &&
            $0.record.storage == .external && $0.verifiedRoot?.sameNode(directory.identity) == true }) {
            _ = try resolved(existing)
            if existing.record.state == .installed { try registerResource(.init(rawValue: existing.record.id.rawValue)) }
            return existing.record.id
        }
        let id = ModelID()
        disk.records.append(StoredRecord(record: .init(id: id, catalogID: catalogID, revision: entry.revision,
            storage: .external, state: .registered, availability: .available, downloadedBytes: 0,
            totalBytes: entry.totalBytes, error: nil, directory: scope.url, activeLeaseCount: 0,
            registrationState: .pending), bookmark: scope.bookmark,
            recipeIdentity: try Self.recipeIdentity(entry)))
        externalScopes[id] = scope
        do { try persist() } catch { disk.records.removeAll { $0.record.id == id }; externalScopes[id] = nil; throw error }
        launchVerification(id, scope: scope, selection: selection)
        let worker = workers[id]
        await withTaskCancellationHandler { await worker?.value } onCancel: { worker?.cancel() }
        try Task.checkCancellation()
        let completed = try stored(id)
        if cancelledOperations.contains(id) { throw ModelLibraryError.operationPaused }
        guard completed.record.state == .installed || completed.record.state == .preparationRequired else {
            throw ModelLibraryError.integrity(completed.record.error ?? "模型校验未完成。")
        }
        let verifiedRecord = try stored(id)
        mutate(id) { $0.record.registrationState = entry.preparation == .none ? .registered : .unregistered }
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = verifiedRecord }; throw error
        }
        return id
    }

    /// Creates a separate installation ID. The source registration and its bookmark
    /// remain available; the copy contains only fixed catalog files.
    public func copyExistingToLibrary(_ sourceID: ModelID) async throws -> ModelID {
        try await copyExistingToLibrary(sourceID, checkpoint: { _ in })
    }

    private func managedCopy(of source: StoredRecord) -> StoredRecord? {
        disk.records.first {
            $0.record.catalogID == source.record.catalogID && $0.record.storage == .managed &&
                $0.control?.role == source.control?.role && $0.control?.parentResourceID?.modelID == source.record.id &&
                $0.control?.fileState != .deleted
        }
    }

    func copyExistingToLibrary(_ sourceID: ModelID,
                               checkpoint: @escaping @Sendable (UInt64) throws -> Void,
                               afterIndexRename: @escaping @Sendable () throws -> Void = {},
                               additionOwner: UUID? = nil) async throws -> ModelID {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner); try Task.checkCancellation()
        try recoverLocalPublication()
        try requireACERecovery(for: sourceID)
        let original = try stored(sourceID)
        try requireOffered(original.record.catalogID)
        guard original.record.storage == .external,
              [.installed, .preparationRequired].contains(original.record.state) else {
            throw ModelLibraryError.unavailable("请先校验保留原位置的模型，再复制到模型库。", presentationCode: "model.failure.externalVerificationRequired")
        }
        if let existing = managedCopy(of: original) {
            let id = existing.record.id
            try requireACERecovery(for: id)
            let reusable = try stored(id)
            guard [.installed, .preparationRequired].contains(reusable.record.state) else {
                throw ModelLibraryError.busy("已有同版本受管理安装尚未完成，请先处理该记录。", presentationCode: "model.failure.managedVersionIncomplete")
            }
            _ = try resolved(reusable)
            return id
        }
        // Copy only today's data inventory from a verified legacy original.
        let entry = try catalogEntry(original.record.catalogID)
        if ModelACEPreparation.supports(entry) { try requireACELibraryRecoveryCleared() }
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        try validateManagedRoot(root)
        let source = try resolved(original)
        let copyFiles = try original.control?.preparationRecipe == ModelACEPreparation.recipe ? ModelACEPreparation.requiredFiles(in: source, entry: entry) : original.control?.role == .execution ? Self.preparedFiles(in: source, entry: entry) : entry.files
        let verifiedSource = try stored(sourceID)
        var expectedFiles = verifiedSource.verifiedFiles
        if try Self.legacyACEInventory(verifiedSource, current: entry) != nil {
            for file in ModelACEPreparation.legacyCode { expectedFiles.removeValue(forKey: file.path) }
        }
        let expected = ModelRequiredTree(files: expectedFiles, directories: verifiedSource.verifiedDirectories ?? [:])
        return try await publishIndependentCopy(original: original, source: source, root: root,
            entry: entry, copyFiles: copyFiles, expected: expected, checkpoint: checkpoint, afterIndexRename: afterIndexRename)
    }

    // A foreign source has a temporary lease only. No selectable external row,
    // parent link, bookmark, queue or credential is imported from its owner.
    private func publishIndependentCopy(original: StoredRecord?, source: ModelDirectory, root: ModelDirectory,
        entry: ModelCatalogEntry, copyFiles: [ModelFile], expected: ModelRequiredTree,
        checkpoint: @escaping @Sendable (UInt64) throws -> Void,
        afterIndexRename: @escaping @Sendable () throws -> Void,
        foreignLibrary: ForeignInstallations? = nil) async throws -> ModelID {
        let sourceID = original?.record.id ?? ModelID()
        let totalBytes = copyFiles.reduce(UInt64(0)) { $0 + $1.size }
        try requireLocalSpace(totalBytes)
        guard try source.requiredTree(paths: Set(copyFiles.map(\.path))) == expected else {
            throw ModelLibraryError.integrity("原始模型必要文件已改变，请重新校验。", presentationCode: "model.failure.sourceReverificationRequired")
        }
        let id = ModelID()
        copyKnownFiles = [:]
        let staging = try root.child("Staging")
        guard !(try Self.exists(id.description, in: staging)) else { throw ModelLibraryError.busy("暂存标识冲突，请重试。", presentationCode: "model.failure.stagingIdentityConflict") }
        let stage = try staging.child(id.description, create: true)
        let marker = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + entry.revision).utf8)
        let content: ModelDirectory
        do {
            try stage.atomicWrite(marker, to: "owner", replace: false)
            content = try stage.child("Content", create: true)
        } catch {
            let setupError = error
            do {
                if try Self.exists("owner", in: stage) {
                    let unfinished = try Self.exists("Content", in: stage) ? stage.child("Content") : nil
                    try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: unfinished)
                } else {
                    guard try stage.entries(expectedPaths: []).isEmpty,
                          unlinkat(staging.descriptor, id.description, AT_REMOVEDIR) == 0 else {
                        throw ModelLibraryError.unsafePath("复制暂存目录含未知文件，已保留。", presentationCode: "model.failure.copyUnknownStagingRetained")
                    }
                }
            } catch {
                throw ModelLibraryError.storage("复制未开始，暂存清理未完成：\(error.localizedDescription)", presentationCode: "model.failure.copySetupCleanupIncomplete", arguments: WorkflowIssue.causeArguments(for: error))
            }
            throw setupError
        }
        let lease = ModelUsageLease(id: UUID(), modelID: sourceID,
                                    reference: .init(directory: source.url, revision: entry.revision))
        leases[lease.id] = lease; disk.revision &+= 1
        currentCopy = .init(sourceID: sourceID, copiedBytes: 0, totalBytes: totalBytes)
        defer {
            additionBytes -= min(additionBytes, currentCopy?.copiedBytes ?? 0)
            release(lease); copyJob = nil; currentCopy = nil; copyKnownFiles = [:]
            scheduleDownloads()
            disk.revision &+= 1
        }
        let job = Task.detached { [self] in
            try await content.copyRequired(copyFiles, from: source, expected: expected) { path, bytes, identity in
                await self.noteCopy(path: path, bytes: bytes, identity: identity, sourceID: sourceID, total: totalBytes)
                try checkpoint(bytes)
            }
            try Task.checkCancellation()
            return try content.verifyInstallation(entry, files: copyFiles)
        }
        copyJob = job
        var publishedFiles: [String: ModelFileIdentity]?
        var indexPublished = false
        do {
            let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            guard try source.requiredTree(paths: Set(copyFiles.map(\.path))) == expected,
                  try content.entries(expectedPaths: Set(copyFiles.map(\.path))) == verified else {
                throw ModelLibraryError.integrity("发布前原始文件或复制内容已改变。", presentationCode: "model.failure.copyChangedBeforePublication")
            }
            let installations = try root.child("Installations")
            try validateManagedRoot(root); try content.validateLocation()
            try foreignLibrary?.validateAuthority()
            var copiedControl = original?.control ?? .init(fileState: .verified, origin: .local)
            copiedControl.origin = .local; copiedControl.downloadOwner = nil
            copiedControl.executionCopyID = nil // A new independent installation never inherits an alias.
            copiedControl.parentResourceID = original.map { .init(rawValue: $0.record.id.rawValue) }
            let publishedRecord = StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
                storage: .managed, state: original?.record.state ?? .installed,
                availability: .available, downloadedBytes: totalBytes, totalBytes: totalBytes,
                error: nil, directory: installations.url.appendingPathComponent(id.description), activeLeaseCount: 0, registrationState: original?.record.registrationState ?? .registered),
                recipeIdentity: try Self.recipeIdentity(entry), verifiedFiles: verified,
                verifiedRoot: content.identity, publicationRoot: content.identity,
                control: copiedControl)
            try stageLocalPublication(publishedRecord, stagePath: "Staging/" + id.description + "/Content")
            guard renameatx_np(stage.descriptor, "Content", installations.descriptor, id.description, UInt32(RENAME_EXCL)) == 0 else {
                throw ModelDirectory.failure("原子发布复制模型", presentationCode: "model.fileFailure.publishCopiedModel")
            }
            publishedFiles = verified
            guard fsync(installations.descriptor) == 0, fsync(stage.descriptor) == 0 else {
                throw ModelDirectory.failure("同步复制模型发布目录", presentationCode: "model.fileFailure.syncPublishedCopyDirectory")
            }
            try Task.checkCancellation()
            let installed = try installations.child(id.description)
            guard installed.identity.sameNode(content.identity),
                  try installed.entries(expectedPaths: Set(copyFiles.map(\.path))) == verified else {
                throw ModelLibraryError.integrity("发布后复制文件已改变，已保留原件。", presentationCode: "model.failure.copyChangedAfterPublication")
            }
            indexPublished = true // Published bytes are never deleted because index saving failed.
            do { try commitLocalPublication(publishedRecord, afterRename: afterIndexRename) }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced(let reason) = error {
                    indexPublished = true
                    throw ModelLibraryError.storage("复制模型及索引已发布，但索引目录同步未确认；已保留完整复制目录：\(installed.url.path)。\(reason.localizedDescription)", presentationCode: "model.failure.copyIndexSyncUnconfirmed", arguments: WorkflowIssue.causeArguments(for: reason).merging(["path": installed.url.path]) { _, value in value })
                }
                throw error
            }
            try? cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil)
            return id
        } catch {
            if indexPublished || (try? Self.exists("local-publication.json", in: stateDirectory)) == true {
                // The replacement index is already visible. Removing the copy would
                // leave a durable record pointing at missing content after reopen.
                try? cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil)
                throw error
            }
            if let publishedFiles {
                let installations = try root.child("Installations")
                let installed = try installations.child(id.description)
                guard installed.identity.sameNode(content.identity),
                      try installed.entries(expectedPaths: Set(copyFiles.map(\.path))) == publishedFiles else {
                    throw ModelLibraryError.unsafePath("复制目录发布后发生变化，未回退；原件与索引未覆盖。", presentationCode: "model.failure.publishedCopyRollbackRejected")
                }
                try installed.removeKnownFiles(publishedFiles)
                guard unlinkat(installations.descriptor, id.description, AT_REMOVEDIR) == 0,
                      fsync(installations.descriptor) == 0 else { throw ModelDirectory.failure("回退未登记的复制目录", presentationCode: "model.fileFailure.rollbackUnregisteredCopy") }
                do { try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil) }
                catch { throw ModelLibraryError.storage("复制未登记，发布内容已回退；暂存清理未完成：\(error.localizedDescription)", presentationCode: "model.failure.copyRollbackCleanupIncomplete", arguments: WorkflowIssue.causeArguments(for: error)) }
            } else {
                do { try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: content) }
                catch { throw ModelLibraryError.storage("复制未登记，原件保留；暂存清理未完成：\(error.localizedDescription)", presentationCode: "model.failure.copyCleanupIncomplete", arguments: WorkflowIssue.causeArguments(for: error)) }
            }
            throw error
        }
    }

    private func noteCopy(path: String, bytes: UInt64, identity: ModelFileIdentity,
                          sourceID: ModelID, total: UInt64) {
        progressMutation = true
        defer { progressMutation = false }
        copyKnownFiles[path] = identity
        currentCopy = .init(sourceID: sourceID, copiedBytes: bytes, totalBytes: total)
        disk.revision &+= 1
    }

    private func cleanupCopyStage(stage: ModelDirectory, staging: ModelDirectory, marker: Data,
                                  content: ModelDirectory?, knownDirectories: [String: ModelFileIdentity] = [:]) throws {
        guard try stage.read("owner") == marker else { throw ModelLibraryError.unsafePath("复制暂存所有权已改变，保留文件。", presentationCode: "model.failure.copyStagingOwnerChanged") }
        if let content {
            // A cancelled split copy may have created its second empty directory
            // before writing its first leaf. Only our exact still-empty directory
            // may be removed; unknown entries still make the normal guard fail.
            for (name, identity) in knownDirectories {
                let child = try content.child(name)
                guard child.identity.sameNode(identity) else { throw ModelLibraryError.unsafePath("Copy staging directory changed; files retained.", presentationCode: "model.failure.copyStagingDirectoryChanged") }
                if (try? child.entries(expectedPaths: []).isEmpty) == true {
                    guard unlinkat(content.descriptor, name, AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("Remove owned empty copy directory", presentationCode: "model.fileFailure.removeOwnedEmptyCopy") }
                }
            }
            let actual = try content.entries(expectedPaths: Set(copyKnownFiles.keys))
            guard actual == copyKnownFiles else { throw ModelLibraryError.unsafePath("复制暂存文件已改变，保留文件。", presentationCode: "model.failure.copyStagingFileChanged") }
            try content.removeKnownFiles(actual)
            guard unlinkat(stage.descriptor, "Content", AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("移除空复制暂存目录", presentationCode: "model.fileFailure.removeEmptyCopyStaging") }
        }
        let owner = try stage.fileIdentity("owner")
        try stage.removeKnownFiles(["owner": owner])
        guard unlinkat(staging.descriptor, stage.url.lastPathComponent, AT_REMOVEDIR) == 0,
              fsync(staging.descriptor) == 0 else { throw ModelDirectory.failure("移除空复制暂存任务", presentationCode: "model.fileFailure.removeEmptyCopyTask") }
    }

    public func rebind(_ id: ModelID, to selected: URL,
        preparedValidator: (@Sendable (URL) async throws -> ModelReference)? = nil) async throws {
        try requireAdmission(); try requireIdleWorker(); try requireACERecovery(for: id); try settlePreparedPublication(for: id)
        // Rebinding also owns the heavy-operation slot. Downloads enqueued while
        // its validator runs must be reconsidered after either outcome drains.
        defer { scheduleDownloads() }
        guard !leases.values.contains(where: { $0.modelID == id }) else { throw ModelLibraryError.busy("模型仍用于运行或排队任务，不能重新定位。", presentationCode: "model.failure.modelRelocationBusy") }
        let previous = try stored(id)
        guard !(previous.needsWanTokenizerUpgrade == true && previous.control?.role == .execution) else {
            throw ModelLibraryError.unavailable("旧 Wan 执行包缺少独立分词资源。请补齐原始资源并重新准备执行包；旧文件未修改。", presentationCode: "model.failure.wanTokenizerUpgradeRequired")
        }
        guard previous.record.storage == .external else {
            throw ModelLibraryError.busy("受管理模型请通过更换模型库位置来重新定位整个模型库。", presentationCode: "model.failure.managedRelocationRequired")
        }
        let candidate = try ModelScopedLocation(selected, readOnly: true)
        try requireOutsideLibraryStorage(ModelDirectory(candidate.url))
        try checkACESelection(ModelDirectory(candidate.url))
        let previousScope = externalScopes[id]
        cancelledOperations.remove(id)
        setState(id, .verifying)
        do { try persist() } catch { mutate(id) { $0 = previous }; throw error }
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let entry = try await self.entry(for: id)
                let directory = try ModelDirectory(candidate.url)
                let verified: ModelRequiredTree
                if previous.control?.role == .execution {
                    guard let preparedValidator else { throw ModelLibraryError.unavailable("执行包验证引擎尚不可用。", presentationCode: "model.failure.preparedValidationEngineUnavailable") }
                    let reference = try await preparedValidator(directory.url)
                    guard reference.directory.standardizedFileURL == directory.url.standardizedFileURL,
                          reference.revision?.isEmpty == false,
                          previous.control?.executionRevision == nil || previous.control?.executionRevision == reference.revision else {
                        throw ModelLibraryError.integrity("执行包身份与原记录不符。", presentationCode: "model.failure.preparedRecordIdentityMismatch")
                    }
                    let job = Task.detached { try directory.verifyRequired(Self.preparedFiles(in: directory, entry: entry)) }
                    verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                } else {
                    let job = Task.detached { try Self.verifyExternal(directory, entry: entry) }
                    verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                }
                try Task.checkCancellation()
                await self.commitRebinding(id, scope: candidate, directory: directory, tree: verified, previous: previous, previousScope: previousScope)
            } catch { await self.rollbackRebinding(id, previous: previous, scope: previousScope, error: error) }
        }
        await workers[id]?.value
        if cancelledOperations.contains(id) { throw ModelLibraryError.operationPaused }
        guard try stored(id).record.error == nil else {
            throw ModelLibraryError.integrity(try stored(id).record.error ?? "重新定位未完成。")
        }
    }

    private func commitRebinding(_ id: ModelID, scope: ModelScopedLocation, directory: ModelDirectory,
                                 tree: ModelRequiredTree, previous: StoredRecord, previousScope: ModelScopedLocation?) {
        externalScopes[id] = scope
        mutate(id) {
            if let old = previous.record.directory, old.standardizedFileURL != directory.url.standardizedFileURL || previous.verifiedRoot?.sameNode(directory.identity) != true {
                $0.retiredLocations = (previous.retiredLocations ?? []) + [.init(url: old, root: previous.verifiedRoot)]
            }
            $0.bookmark = scope.bookmark
        }
        verified(id, directory: directory, files: tree.files, directories: tree.directories)
        do { try persist(); workers.removeValue(forKey: id) }
        catch { rollbackRebinding(id, previous: previous, scope: previousScope, error: error) }
    }
    private func rollbackRebinding(_ id: ModelID, previous: StoredRecord, scope: ModelScopedLocation?, error: any Error) {
        if error is CancellationError { cancelledOperations.insert(id) }
        externalScopes[id] = scope
        mutate(id) { $0 = previous; $0.record.error = "新位置校验未完成，已保留原位置：" + error.localizedDescription; $0.record.errorCode = "model.failure.relocationValidationIncomplete"; $0.record.errorArguments = WorkflowIssue.causeArguments(for: error) }
        do { try persist() }
        catch { mutate(id) { $0.record.error = "重新定位失败且状态暂未保存；原位置和文件仍保留。"; $0.record.errorCode = "model.failure.relocationStateNotSaved" } }
        workers.removeValue(forKey: id)
    }

    public func profile(for id: ModelID) throws -> ImageModelProfile {
        guard let profile = try entry(for: id).imageProfile else {
            throw ModelLibraryError.unavailable("所选模型没有已接线的旧图像推理配置。", presentationCode: "model.failure.legacyImageConfigurationMissing")
        }
        return profile
    }
    public func catalogEntry(for id: ModelID) throws -> ModelCatalogEntry { try entry(for: id) }
    public func resolve(_ id: ModelID) throws -> ModelReference {
        try resolveForUse(id).reference
    }
    // Resolve is a point-in-time check. Only acquire transfers the live
    // scope and shared lock to a usage lease, without an unlock/reopen gap.
    private func resolveForUse(_ id: ModelID) throws -> (reference: ModelReference, read: ForeignRead?) {
        try requireAdmission()
        try requireACERecovery(for: id, allowingFinalization: true)
        let value = try stored(id)
        try requireOffered(value.record.catalogID)
        if let copyID = value.control?.executionCopyID {
            let copy = try stored(copyID)
            guard copy.record.catalogID == value.record.catalogID, copy.record.revision == value.record.revision,
                  copy.control?.executionCopyID == nil, value.control?.automaticRegistrationRevoked != true else {
                throw ModelLibraryError.unavailable("The selected copy changed.", presentationCode: "model.failure.knownResourceRevisionMismatch")
            }
            return try resolveForUse(copyID)
        }
        guard value.record.registrationState == .registered, value.deletion == nil,
              value.control?.fileState != .deleted else {
            throw ModelLibraryError.unavailable("该资源未登记或文件已删除；请在模型与下载中处理。", presentationCode: "model.failure.resourceNotRegistered")
        }
        guard value.record.state == .installed else {
            if value.record.state == .preparationRequired {
                throw ModelLibraryError.unavailable("模型原始文件已校验，但仍需准备执行引擎；当前不能用于任务。", presentationCode: "model.failure.preparationStillRequired")
            }
            throw ModelLibraryError.unavailable("模型尚未完成安装和完整校验。", presentationCode: "model.failure.installationVerificationIncomplete")
        }
        do {
            let read = value.record.storage == .foreignLibrary ? try openForeignRecord(value) : nil
            let directory = try read?.source ?? resolved(value)
            if read != nil, value.record.availability != .available {
                mutate(id) { $0.record.availability = .available; $0.record.locationIssue = nil }
            }
            return (.init(directory: directory.url, revision: value.control?.executionRevision ?? value.record.revision,
                          installationID: id.rawValue), read)
        } catch {
            // Admission already found a problem. Publish only this resource's
            // current file state, without a view action or a whole-library scan.
            // Preserve the original diagnostic and never grant a lease on failure.
            checkAvailabilityNow(ids: [id])
            throw error
        }
    }
    public func canPrepareVideo(_ id: ModelID) throws -> Bool {
        try stored(id).record.state == .preparationRequired && (ModelVideoPreparation.profile(for: entry(for: id)) != nil || (wanPreparation != nil && ModelWanPreparation.supports(entry(for: id))))
    }
    /// A separate prepared copy is returned for the existing explicit-model
    /// registration path. Raw download records deliberately remain raw resources.
    public func prepareVideo(_ id: ModelID, in selectedParent: URL) async throws -> URL {
        try await prepareVideo(id, in: selectedParent, checkpoint: { _ in })
    }
    func prepareVideo(_ id: ModelID, in selectedParent: URL, checkpoint: @escaping @Sendable (Int) throws -> Void, managedOutput: ModelID? = nil,
                      completeAddition: (@Sendable (URL) async throws -> ModelReference)? = nil,
                      additionOwner: UUID? = nil) async throws -> URL {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner)
        try requireACERecovery(for: id)
        guard try canPrepareVideo(id) else { throw ModelLibraryError.unavailable("此模型暂未提供原生准备操作。", presentationCode: "model.failure.nativePreparationUnavailable") }
        let original = try stored(id), entry = try entry(for: id)
        let source = try resolved(original)
        let scope = try ModelScopedLocation(selectedParent)
        let parent = try ModelDirectory(scope.url)
        let space = parent.identity.device == libraryRoot?.identity.device ? (entry.additionalPreparationBytes ?? 0) : 0
        try requireLocalSpace(space)
        let lease = ModelUsageLease(id: UUID(), modelID: id, reference: .init(directory: source.url, revision: entry.revision))
        leases[lease.id] = lease; disk.revision &+= 1
        let publicationID = managedOutput ?? (completeAddition == nil ? nil : ModelID())
        let name = managedOutput?.description ?? (entry.id + "-" + UUID().uuidString)
        let converter = wanPreparation
        let journal = stateDirectory
        let writeIntent: @Sendable (ModelDirectory, [String: ModelFileIdentity]) throws -> Void = { stage, files in
            guard let publicationID else { return }
            var control = ModelResourceControl(fileState: .verified, origin: .prepared)
            control.role = .execution; control.parentResourceID = .init(rawValue: id.rawValue)
            control.requiredPaths = files.keys.sorted(); control.preparationRecipe = original.recipeIdentity
            let tree = try stage.requiredTree(paths: Set(files.keys))
            let size = files.values.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let record = StoredRecord(record: .init(id: publicationID, catalogID: entry.id, revision: entry.revision,
                storage: managedOutput == nil ? .external : .managed, state: .installed, availability: .available, downloadedBytes: size, totalBytes: size,
                error: nil, directory: parent.url.appendingPathComponent(name), activeLeaseCount: 0, registrationState: .unregistered),
                recipeIdentity: original.recipeIdentity, verifiedFiles: tree.files, verifiedDirectories: tree.directories,
                verifiedRoot: stage.identity, publicationRoot: stage.identity, control: control)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            if managedOutput != nil {
                try journal.atomicWrite(encoder.encode(LocalPublication(record: record, stagePath: "Installations/" + stage.url.lastPathComponent)), to: "local-publication.json", replace: true)
            } else {
                let intent = PreparedPublication(record: record, parentBookmark: scope.bookmark,
                    parentIdentity: parent.identity, stageLeaf: stage.url.lastPathComponent, finalLeaf: name)
                try journal.atomicWrite(encoder.encode(intent), to: "prepared-publication.json", replace: false)
            }
        }
        additionBytes = 0
        conversionBytes = space
        let conversion = Task.detached {
            if ModelWanPreparation.supports(entry), let converter {
                return try await ModelWanPreparation.prepare(source: source, entry: entry, parent: parent, name: name,
                    externalRawProjection: original.record.storage == .external && ModelWanPreparation.allowsExternalRawProjection(entry), converter: { source, destination in
                        self.wanStaging.withLock { $0 = (parent, destination.lastPathComponent) }
                        defer { self.wanStaging.withLock { $0 = nil } }
                        try await converter(source, destination)
                        self.remainingConversion.withLock { $0 = 0 }
                    }, beforePublish: writeIntent)
            }
            return try ModelVideoPreparation.prepare(source: source, entry: entry, parent: parent, name: name, checkpoint: checkpoint,
                written: { bytes in self.remainingConversion.withLock { $0 -= min($0, bytes) } },
                beforePublish: writeIntent)
        }
        let job = Task { [weak self] in
            try await withTaskCancellationHandler {
                let url = try await conversion.value
                guard let self else { throw CancellationError() }
                // The tracked operation includes inventory publication, so shutdown
                // drains this commit before releasing scopes and the source lease.
                let child: ModelID
                if let publicationID, managedOutput == nil {
                    try await self.recoverPreparedPublication()
                    child = publicationID
                } else { child = try await self.recordPreparedOutput(url, parentID: id, managedID: managedOutput) }
                await self.conversionPublished(id, owner: lease.id)
                if let completeAddition {
                    try await self.registerDuringPreparation(child, parentID: id, owner: lease.id, validate: completeAddition)
                }
                return url
            } onCancel: { conversion.cancel() }
        }
        preparationJobs[id] = (job, lease, scope)
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        finishPreparation(id, lease: lease, result: result)
        return try result.get()
    }
    private func conversionPublished(_ id: ModelID, owner: UUID) {
        if preparationJobs[id]?.lease.id == owner { conversionBytes = 0 }
    }
    private func finishPreparation(_ id: ModelID, lease: ModelUsageLease, result: Result<URL, any Error>) {
        if case .failure(let error) = result,
           case .resourceCleanupUnconfirmed = error as? InferenceFailure {
            // Retain the task, source lease and destination scope. A returned
            // error is not proof that the child process stopped using files.
            mutate(id) { $0.record.retainFailure(error) }
            return
        }
        if preparationJobs[id]?.lease.id == lease.id { preparationJobs.removeValue(forKey: id); conversionBytes = 0 }
        release(lease)
        scheduleDownloads()
    }
    public func acquire(_ id: ModelID) throws -> ModelUsageLease {
        let effectiveID = try stored(id).control?.executionCopyID ?? id
        guard !cleanupReservations.contains(id), !cleanupReservations.contains(effectiveID) else {
            throw ModelLibraryError.busy("Model files are being cleaned.", presentationCode: "model.failure.modelCleanupBusy")
        }
        let (reference, read) = try resolveForUse(id)
        let lease = ModelUsageLease(id: UUID(), modelID: effectiveID, reference: reference)
        foreignReads[lease.id] = read
        leases[lease.id] = lease; disk.revision &+= 1
        return lease
    }
    /// Pins an unchanged, verified raw installation for an optional backup.
    /// Preparation-required resources are valid backup sources, not inference inputs.
    public func acquireForBackup(_ id: ModelID) throws -> ModelUsageLease {
        try requireAdmission()
        try requireACERecovery(for: id, allowingFinalization: true)
        let value = try stored(id)
        guard value.control?.role != .execution else {
            throw ModelLibraryError.unavailable("Prepared execution-package backup is not supported by this backup format. The original package can be backed up separately.", presentationCode: "model.failure.preparedBackupUnsupported")
        }
        guard value.deletion == nil, value.control?.fileState != .deleted, [.installed, .preparationRequired].contains(value.record.state) else {
            throw ModelLibraryError.unavailable("模型尚未完成安装和完整校验，不能备份。", presentationCode: "model.failure.backupVerificationIncomplete")
        }
        let read = value.record.storage == .foreignLibrary ? try openForeignRecord(value) : nil
        let directory = try read?.source ?? resolved(value)
        let lease = ModelUsageLease(id: UUID(), modelID: id,
                                    reference: .init(directory: directory.url, revision: value.record.revision))
        foreignReads[lease.id] = read
        leases[lease.id] = lease; disk.revision &+= 1
        return lease
    }
    public func release(_ lease: ModelUsageLease) {
        guard leases[lease.id]?.modelID == lease.modelID else { return }
        foreignReads.removeValue(forKey: lease.id)
        leases.removeValue(forKey: lease.id); disk.revision &+= 1
    }

    public func preparationIdentity(for lease: ModelUsageLease) throws -> String? {
        guard leases[lease.id]?.modelID == lease.modelID else {
            throw ModelLibraryError.unavailable("Model usage has ended.", presentationCode: "modelManagement.targetChanged")
        }
        return try stored(lease.modelID).control?.preparationRecipe
    }

    public func remove(_ id: ModelID) async throws {
        try requireAdmission(); try requireIdleWorker()
        try requireACERecovery(for: id); try recoverLocalPublication(); try settlePreparedPublication(for: id)
        guard try acePreparationIntent(for: id) == nil else {
            throw ModelLibraryError.busy("Model preparation is awaiting recovery.", presentationCode: "model.failure.preparationRecoveryPending")
        }
        guard !leases.values.contains(where: { $0.modelID == id }) else { throw ModelLibraryError.busy("该模型仍用于运行或排队任务，不能移除。", presentationCode: "model.failure.modelRemovalBusy") }
        let value = try stored(id)
        if value.record.storage == .external || value.record.storage == .foreignLibrary {
            let previousRecords = disk.records, previousScope = externalScopes[id]
            disk.records.removeAll { $0.record.id == id }; externalScopes.removeValue(forKey: id)
            disk.downloads?.removeAll { $0.resourceID.modelID == id }
            do { try persist() } catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                disk.records = previousRecords; externalScopes[id] = previousScope; throw error
            }
            return
        }
        setState(id, .verifying)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.performRemoval(id, original: value)
                await self.finishRemoval(id)
            } catch { await self.workerEnded(id, error: error) }
        }
        await workers[id]?.value
        if let failure = disk.records.first(where: { $0.record.id == id }) {
            throw ModelLibraryError.storage(failure.record.error ?? "模型未移除。")
        }
    }

    private func performRemoval(_ id: ModelID, original: StoredRecord) async throws {
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库不可用。", presentationCode: "model.failure.libraryUnavailable") }
        try validateManagedRoot(root)
        if try Self.exists("Installations/" + id.description, in: root) {
            guard original.verifiedRoot != nil else {
                throw ModelLibraryError.unsafePath("已发布目录尚无完整校验记录，请先恢复校验；未删除或遗忘该目录。", presentationCode: "model.failure.publishedValidationMissing")
            }
            let directory = try resolved(original)
            let entry = try entry(for: id)
            let files = try original.control?.role == .execution ? Self.preparedFiles(in: directory, entry: entry) : entry.files
            let job = Task.detached { try directory.verify(files) }
            let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            try validateManagedRoot(root)
            try directory.removeKnownFiles(verified)
            let installations = try root.child("Installations")
            guard unlinkat(installations.descriptor, id.description, AT_REMOVEDIR) == 0,
                  fsync(installations.descriptor) == 0 else { throw ModelDirectory.failure("移除空模型安装目录", presentationCode: "model.fileFailure.removeEmptyInstallation") }
        } else {
            let content = try stagingContent(id, create: true)
            let actual = try content.entries(expectedPaths: Set(try entry(for: id).files.map(\.path)))
            guard actual.allSatisfy({ path, identity in original.files[path]?.identity.sameNode(identity) == true }) else {
                throw ModelLibraryError.unsafePath("暂存目录包含未知或已替换的内容，未删除。", presentationCode: "model.failure.stagingContentChanged")
            }
            try Task.checkCancellation()
            try validateManagedRoot(root)
            try content.removeKnownFiles(actual)
        }
        // The marker and empty staging directory are owned independently of the published model.
        if try Self.exists("Staging/" + id.description, in: root) {
            let stage = try root.child("Staging/" + id.description)
            if try Self.exists("Content", in: stage) {
                guard unlinkat(stage.descriptor, "Content", AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("清理空暂存目录", presentationCode: "model.fileFailure.cleanupEmptyStaging") }
            }
            let expected = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + original.record.revision).utf8)
            guard try stage.read("owner") == expected else { throw ModelLibraryError.unsafePath("暂存目录所有权已改变，已停止清理。", presentationCode: "model.failure.stagingCleanupOwnerChanged") }
            let marker = try stage.fileIdentity("owner")
            try stage.removeKnownFiles(["owner": marker])
            let staging = try root.child("Staging")
            guard unlinkat(staging.descriptor, id.description, AT_REMOVEDIR) == 0,
                  fsync(staging.descriptor) == 0 else { throw ModelDirectory.failure("清理暂存任务", presentationCode: "model.fileFailure.cleanupStagingTask") }
        }
    }
    private func finishRemoval(_ id: ModelID) {
        let previous = disk.records
        disk.records.removeAll { $0.record.id == id }
        disk.downloads?.removeAll { $0.resourceID.modelID == id }
        do { try persist(); workers.removeValue(forKey: id) }
        catch { disk.records = previous; workerEnded(id, error: error) }
    }

    public func shutdown() async throws {
        guard indexFailure == nil else { return }
        accepting = false
        retryWake?.cancel(); retryWake = nil
        disk.queueState = .waitingForResume
        do {
            // The enclosing scan owns the security scope and shared lock across
            // individual hash jobs. Cancel every scan before draining any one.
            let inspections = localInspections
            for job in inspections.values { job.cancel() }
            for (id, job) in inspections {
                _ = await job.result
                localInspections[id] = nil
            }
            if let addition = localAddition {
                addition.job.cancel()
                _ = await addition.job.result
                finishLocalAddition(addition.id)
            }
            if let preparingACE = acePreparationJob {
                preparingACE.cancel()
                _ = await preparingACE.result
            }
            let preparing = preparationJobs
            for task in preparing.values { task.job.cancel() }
            for (id, task) in preparing {
                let result = await task.job.result
                finishPreparation(id, lease: task.lease, result: result)
            }
            let pending = Array(workers.values)
            for worker in pending { worker.cancel() }
            for worker in pending { await worker.value }
            if let copyJob {
                copyJob.cancel()
                _ = await copyJob.result
                while self.copyJob != nil { await Task.yield() }
            }
            guard leases.isEmpty else { throw ModelLibraryError.busy("推理任务仍持有模型，请先取消并等待资源释放。", presentationCode: "model.failure.modelLeaseActive") }
            try persist()
            externalScopes = [:]; libraryRoot = nil; libraryLock = nil; rootScope = nil
        } catch {
            accepting = true
            throw error
        }
    }

    private func launchInstallation(_ id: ModelID) {
        cancelledOperations.remove(id)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do { try await self.performInstallation(id); await self.workerEnded(id, error: nil) }
            catch { await self.workerEnded(id, error: error) }
        }
    }
    private func launchVerification(_ id: ModelID, scope: ModelScopedLocation, selection: ModelLocalFileSelection? = nil) {
        cancelledOperations.remove(id)
        setState(id, .verifying)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let entry = try await self.entry(for: id)
                let directory = try ModelDirectory(scope.url)
                let job = Task.detached { try Self.verifyExternal(directory, entry: entry) }
                let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                try selection?.validateOriginal(in: directory)
                await self.verified(id, directory: directory, files: verified.files, directories: verified.directories)
                await self.workerEnded(id, error: nil)
            } catch { await self.workerEnded(id, error: error) }
        }
    }
    private static func verifyExternal(_ directory: ModelDirectory, entry: ModelCatalogEntry) throws -> ModelRequiredTree {
        if ModelACEPreparation.supports(entry), try Self.exists(ModelACEPreparation.directory, in: directory) {
            return try directory.verifyRequired(ModelACEPreparation.requiredFiles(in: directory, entry: entry))
        }
        return try directory.verifyRequiredInstallation(entry)
    }

    private func verified(_ id: ModelID, directory: ModelDirectory, files: [String: ModelFileIdentity],
                          directories: [String: ModelFileIdentity]? = nil) {
        let needsPreparation = (try? entry(for: id).preparation) == .required
        let acePrepared = (try? ModelACEPreparation.supports(entry(for: id))) == true && files.keys.contains(ModelACEPreparation.directory + "/manifest.json")
        mutate(id) {
            $0.needsWanTokenizerUpgrade = nil
            $0.control?.requiresTokenizerUpgrade = nil
            $0.verifiedRoot = directory.identity; $0.verifiedFiles = files; $0.verifiedDirectories = directories
            $0.record.directory = directory.url; $0.record.downloadedBytes = $0.record.totalBytes
            $0.record.state = needsPreparation && $0.control?.role != .execution ? .preparationRequired : .installed
            $0.record.error = nil; $0.record.availability = .available; $0.record.locationIssue = nil
            if $0.control == nil { $0.control = .init(fileState: .verified, origin: .local) }
            $0.control?.fileState = .verified; $0.control?.lastVerified = Date()
            if acePrepared {
                $0.control?.preparationRecipe = ModelACEPreparation.recipe
                $0.control?.requiredPaths = files.keys.sorted()
                $0.record = $0.record.replacingTotalBytes(files.values.reduce(0) { $0 + UInt64($1.size) })
                $0.record.downloadedBytes = $0.record.totalBytes
            }

        }
    }
    private func workerEnded(_ id: ModelID, error: (any Error)?) {
        if let active = activeDownload, active.resource == id {
            finishDownload(active.task, attempt: active.attempt, generation: active.generation, error: error)
            return
        }
        if let error {
            if error is CancellationError { cancelledOperations.insert(id) }
            setState(id, error is CancellationError ? .paused : .failed)
            mutate(id) { if error is CancellationError { $0.record.error = nil } else { $0.record.retainFailure(error) } }
        }
        do { try persist() }
        catch { mutate(id) {
            // persist already exposes the independent save failure on queueError.
            // Keep the primary operation cause when updating its raw history.
            let primaryCode = $0.record.errorCode, primaryArguments = $0.record.errorArguments
            $0.record.error = [$0.record.error, "状态保存失败：" + error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
            $0.record.errorCode = primaryCode ?? "model.failure.stateSaveFailed"
            $0.record.errorArguments = primaryCode == nil ? WorkflowIssue.causeArguments(for: error) : primaryArguments
        } }
        workers.removeValue(forKey: id)
        scheduleDownloads()
    }

    private func performInstallation(_ id: ModelID) async throws {
        let entry = try entry(for: id)
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        let installations = try root.child("Installations", create: true)
        if try Self.exists(id.description, in: installations) {
            let candidate = try installations.child(id.description)
            guard let expected = try stored(id).publicationRoot, expected.sameNode(candidate.identity) else {
                throw ModelLibraryError.unsafePath("安装位置已有未知内容，未覆盖或删除。", presentationCode: "model.failure.installationUnknownContent")
            }
            if try stored(id).needsWanTokenizerUpgrade == true {
                let stored = try stored(id)
                guard ModelWanPreparation.supports(entry), stored.record.storage == .managed,
                      stored.control?.role != .execution, !leases.values.contains(where: { $0.modelID == id }),
                      let previous = stored.precedingRecipeIdentity,
                      try Self.isWanTokenizerUpgrade(from: previous, to: entry) else {
                    throw ModelLibraryError.integrity("此旧执行包或外部资源需重新校验并准备；未写入原始目录。", presentationCode: "model.failure.legacyResourcePreparationRequired")
                }
                let existing = try candidate.entries(expectedPaths: Set(entry.files.map(\.path)))
                for (path, identity) in existing {
                    if let progress = stored.files[path], let file = entry.files.first(where: { $0.path == path }), progress.completed < file.size {
                        guard progress.identity.sameNode(identity), identity.size >= 0,
                              UInt64(identity.size) >= progress.completed,
                              UInt64(identity.size) <= min(file.size, progress.completed + Self.chunkBytes) else {
                            throw ModelLibraryError.integrity("Wan 分词资源断点已改变，未写入。", presentationCode: "model.failure.wanTokenizerPartialChanged")
                        }
                    } else {
                        guard let expected = stored.files[path]?.identity ?? stored.verifiedFiles[path], expected == identity else {
                            throw ModelLibraryError.integrity("Wan 升级前资源身份已改变，未写入。", presentationCode: "model.failure.wanUpgradeIdentityChanged")
                        }
                    }
                }
                if activeDownload?.resource == id { try requireQueueSpace() }
                try requireSpace(entry.totalBytes - min(entry.totalBytes, stored.record.downloadedBytes))
                for file in entry.files {
                    if self.disk.records.first(where: { $0.record.id == id })?.files[file.path] == nil {
                        if let old = stored.verifiedFiles[file.path], old == existing[file.path] {
                            mutate(id) { $0.files[file.path] = .init(completed: file.size, identity: old) }
                        } else {
                            guard file.path.hasPrefix("google/umt5-xxl/"), existing[file.path] == nil else {
                                throw ModelLibraryError.integrity("Wan 升级只允许补充固定分词资源，未重写权重。", presentationCode: "model.failure.wanTokenizerUpgradeOnly")
                            }
                            try createDownloadLeaf(file.path, model: id, content: candidate)
                        }
                        try persist()
                    }
                }
                setState(id, .downloading); try persist()
                for file in entry.files { try await download(file, model: id, content: candidate, entry: entry) }
                try checkpoint("wanTokenizerUpgrade.directorySync")
                for path in ["google/umt5-xxl", "google"] {
                    let directory = try candidate.child(path)
                    guard fsync(directory.descriptor) == 0 else { throw ModelDirectory.failure("保存分词资源目录", presentationCode: "model.fileFailure.saveTokenizerDirectory") }
                }
                guard fsync(candidate.descriptor) == 0 else { throw ModelDirectory.failure("保存模型目录", presentationCode: "model.fileFailure.saveModelDirectory") }
            }
            setState(id, .verifying)
            let job = Task.detached { try candidate.verifyInstallation(entry, files: entry.files) }
            let files = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            verified(id, directory: candidate, files: files)
            return
        }
        // Check the remaining queue before writing, but not when verifying
        // an already published installation to recover its missing receipt.
        if entry.id == ModelACEPreparation.catalogID {
            // A pre-upgrade stage can retain complete pinned leaves. Never
            // fetch, truncate or publish a partial historical script.
            let progress = try stored(id).files
            guard entry.files.filter({ $0.path.hasSuffix(".py") }).allSatisfy({
                progress[$0.path]?.completed == $0.size
            }) else {
                throw ModelLibraryError.integrity("固定下载配方已改变；保留已有文件，拒绝混合断点。", presentationCode: "model.failure.downloadRecipeChanged")
            }
        }
        if activeDownload?.resource == id { try requireQueueSpace() }
        let content = try stagingContent(id, create: true)
        let existing = try content.entries(expectedPaths: Set(entry.files.map(\.path)))
        for (path, identity) in existing {
            guard try stored(id).files[path]?.identity.sameNode(identity) == true else {
                throw ModelLibraryError.unsafePath("暂存文件身份未知，未覆盖；请检查安装目录。", presentationCode: "model.failure.unknownStagingIdentity")
            }
        }
        let remaining = entry.totalBytes - min(entry.totalBytes, try stored(id).record.downloadedBytes)
        try requireSpace(remaining)
        for file in entry.files where try stored(id).files[file.path] == nil {
            try createDownloadLeaf(file.path, model: id, content: content)
        }
        setState(id, .downloading); try persist()
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(2, entry.files.count) {
                let file = entry.files[next]; next += 1
                group.addTask { try await self.download(file, model: id, content: content, entry: entry) }
            }
            while try await group.next() != nil {
                if next < entry.files.count {
                    let file = entry.files[next]; next += 1
                    group.addTask { try await self.download(file, model: id, content: content, entry: entry) }
                }
            }
        }
        setState(id, .verifying); try persist()
        let job = Task.detached { try content.verifyInstallation(entry, files: entry.files) }
        let verifiedFiles = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        setState(id, .publishing)
        mutate(id) { $0.publicationRoot = content.identity }
        try persist()
        let stage = try root.child("Staging/" + id.description)
        try validateManagedRoot(root); try content.validateLocation()
        guard renameatx_np(stage.descriptor, "Content", installations.descriptor, id.description, UInt32(RENAME_EXCL)) == 0,
              fsync(installations.descriptor) == 0, fsync(stage.descriptor) == 0 else {
            throw ModelDirectory.failure("原子发布模型（不会覆盖已有内容）", presentationCode: "model.fileFailure.publishModelWithoutOverwrite")
        }
        let installed = try installations.child(id.description)
        guard installed.identity.sameNode(content.identity), try installed.entries(expectedPaths: Set(entry.files.map(\.path))) == verifiedFiles else {
            throw ModelLibraryError.integrity("发布后模型身份发生变化，已保留文件。", presentationCode: "model.failure.publishedModelIdentityChanged")
        }
        verified(id, directory: installed, files: verifiedFiles)
    }

    private func createDownloadLeaf(_ path: String, model id: ModelID, content: ModelDirectory) throws {
        let descriptor = try content.openFile(path, writing: true, create: true)
        let identity = try ModelDirectory.identity(descriptor, regular: true)
        Darwin.close(descriptor)
        mutate(id) { $0.files[path] = .init(completed: 0, identity: identity) }
        do {
            try checkpoint("download.createdLeaf")
            try persist()
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            // This ledger was not published. Remove it even when unlink succeeded
            // but directory synchronization fails; never persist a ghost offset.
            mutate(id) { $0.files[path] = nil }
            do { try content.removeCreatedEmptyFile(path, expected: identity) }
            catch let cleanup { throw ModelLibraryError.storage(error.localizedDescription + "\n" + cleanup.localizedDescription) }
            throw error
        }
    }

    private func transfer(_ range: ModelByteRange, to fd: Int32,
                          checkpoints: AsyncStream<ModelFileIdentity>.Continuation) async throws {
        defer { checkpoints.finish() }
        var request = range
        request.checkpoints = checkpoints
        try await transport.download(request, to: fd)
    }

    private func saveDownloadProgress(_ file: ModelFile, model id: ModelID, identity: ModelFileIdentity,
                                      validator: ModelRangeValidator) throws {
        let offset = UInt64(identity.size)
        progressMutation = true
        defer { progressMutation = false }
        mutate(id) {
            $0.files[file.path] = .init(completed: offset, identity: identity,
                                       entityTagDigest: offset < file.size ? validator.current : nil)
            $0.record.downloadedBytes = $0.files.values.reduce(0) { $0 + $1.completed }
        }
        try persist()
    }

    private func download(_ file: ModelFile, model id: ModelID, content: ModelDirectory, entry: ModelCatalogEntry) async throws {
        var offset = try stored(id).files[file.path]!.completed
        if offset == file.size {
            let fd = try content.openFile(file.path, writing: false); defer { Darwin.close(fd) }
            guard try ModelDirectory.identity(fd, regular: true) == stored(id).files[file.path]?.identity else {
                throw ModelLibraryError.integrity("完整模型文件身份已改变，未重新写入：\(file.path)", presentationCode: "model.failure.completeFileChanged", arguments: ["path": String(describing: file.path)])
            }
            return
        }
        let fd = try content.openFile(file.path, writing: true)
        defer { Darwin.close(fd) }
        let actual = try ModelDirectory.identity(fd, regular: true)
        guard let expected = try stored(id).files[file.path], expected.identity.sameNode(actual),
              actual.size >= 0, UInt64(actual.size) >= offset, UInt64(actual.size) <= min(file.size, offset + Self.chunkBytes) else {
            throw ModelLibraryError.integrity("断点文件已被替换或大小异常：\(file.path)", presentationCode: "model.failure.partialFileChanged", arguments: ["path": String(describing: file.path)])
        }
        // A crash or a rejected transfer can leave an uncommitted tail. Only
        // resume from the synced ledger, never credit arbitrary file growth.
        guard (actual.size == offset || ftruncate(fd, off_t(offset)) == 0),
              lseek(fd, off_t(offset), SEEK_SET) == off_t(offset) else {
            throw ModelDirectory.failure("恢复下载断点", presentationCode: "model.fileFailure.recoverDownloadPartial")
        }
        let validator = ModelRangeValidator(expected: expected.entityTagDigest)
        while offset < file.size {
            try Task.checkCancellation(); try content.validateLocation()
            let remainingInChunk = Self.chunkBytes - offset % Self.chunkBytes
            let end = offset + min(remainingInChunk, file.size - offset) - 1
            let url = sourceURL(entry: entry, file: file, start: offset)
            var range = ModelByteRange(url: url, start: offset, end: end, total: file.size)
            range.validator = validator
            if sourceBaseURL == nil, file.source != .githubRaw, let credential = downloadCredential {
                range.credential = credential
                range.authorizedPath = url.path
            }
            let interruption: (any Error)?
            do {
                // The child is drained before closing the descriptor, even when
                // persisting a checkpoint fails or the parent is cancelled.
                let (progress, checkpoints) = AsyncStream<ModelFileIdentity>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let request = range
                async let result: Void = transfer(request, to: fd, checkpoints: checkpoints)
                for await saved in progress {
                    let live = try content.fileIdentity(file.path)
                    guard saved.sameNode(expected.identity), saved.sameNode(live),
                          saved.size > offset, saved.size <= end, live.size >= saved.size, live.size <= end + 1 else {
                        throw ModelByteRange.fileChanged
                    }
                    try saveDownloadProgress(file, model: id, identity: saved, validator: validator)
                    offset = UInt64(saved.size)
                }
                try await result
                interruption = nil
            } catch {
                let body = error as? InterruptedModelBody
                guard body != nil || error is ModelTransientDownloadError || error is CancellationError else { throw error }
                let cause: any Error = body?.failure ?? error
                // The delegate has drained. Its dup shares this descriptor's
                // position, unlike a separate writer appending to the path.
                guard lseek(fd, 0, SEEK_CUR) > offset else { throw cause }
                try range.synchronize(fd)
                interruption = cause
            }
            let current = try ModelDirectory.identity(fd, regular: true)
            guard current.sameNode(expected.identity), current.size == lseek(fd, 0, SEEK_CUR),
                  current.size > offset, current.size <= end + 1,
                  interruption != nil || current.size == end + 1,
                  try content.fileIdentity(file.path) == current else {
                throw ModelByteRange.fileChanged
            }
            offset = UInt64(current.size)
            try saveDownloadProgress(file, model: id, identity: current, validator: validator)
            if let interruption { throw interruption }
            try Task.checkCancellation()
        }
    }

    private func stagingContent(_ id: ModelID, create: Bool) throws -> ModelDirectory {
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        let stage = try root.child("Staging/" + id.description, create: create)
        let marker = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + (try stored(id).record.revision)).utf8)
        if try Self.exists("owner", in: stage) {
            guard try stage.read("owner") == marker else { throw ModelLibraryError.unsafePath("暂存目录所有权不符。", presentationCode: "model.failure.stagingOwnerMismatch") }
        } else {
            guard create else { throw ModelLibraryError.unsafePath("Missing stage owner.", presentationCode: "model.failure.stagingOwnerMismatch") }
            try stage.atomicWrite(marker, to: "owner", replace: false)
        }
        return try stage.child("Content", create: create)
    }

    private func attachRoot(_ scope: ModelScopedLocation, create: Bool, allowRemountRecovery: Bool = false,
                            expectedIdentity: ModelFileIdentity? = nil) throws {
        let selected = try ModelDirectory(scope.url)
        if let expectedIdentity, !selected.identity.sameNode(expectedIdentity) { throw ModelLibraryError.libraryLocationRequired }
        try requireOutsideLibraryStorage(selected)
        let root = try selected.child(".d-model-library", create: create)
        let marker = Data(disk.libraryID.uuidString.utf8)
        if try Self.exists("owner.json", in: root) {
            guard try root.read("owner.json") == marker else { throw ModelLibraryError.unsafePath("所选位置属于另一个模型库，未接管或覆盖。", presentationCode: "model.failure.otherLibraryLocation") }
        } else {
            guard create, try root.entries(expectedPaths: []).isEmpty else { throw ModelLibraryError.unsafePath("模型库目录含未知内容。", presentationCode: "model.failure.unknownLibraryContent") }
            try root.atomicWrite(marker, to: "owner.json", replace: false)
        }
        let volume = try scope.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let originalVolume = disk.rootVolumeUUID ?? disk.rootBookmark.flatMap {
            NSURL.resourceValues(forKeys: [.volumeUUIDStringKey], fromBookmarkData: $0)?[.volumeUUIDStringKey] as? String
        }
        let previousIdentity = disk.rootIdentity
        let remounted = allowRemountRecovery && previousIdentity.map {
            $0.device != root.identity.device && $0.inode == root.identity.inode &&
                originalVolume != nil && originalVolume == volume
        } == true
        if !remounted { try validateRootIdentity(root) }
        let lock: ModelFileHandle
        if let previous = libraryRoot, previous.identity.sameNode(root.identity), let currentLock = libraryLock {
            try validateManagedRoot(root)
            lock = currentLock
        } else { lock = try Self.lock(in: root, path: "library.lock").handle }
        _ = try root.child("Installations", create: true); _ = try root.child("Staging", create: true)
        libraryRoot = root; libraryLock = lock; rootScope = scope; connectionID = UUID()
        disk.rootBookmark = scope.bookmark; disk.rootURL = scope.url; disk.rootIdentity = root.identity
        disk.rootVolumeUUID = volume
        if remounted { disk.rootDeviceBeforeRemount = previousIdentity?.device }
        for index in disk.records.indices where disk.records[index].record.storage == .managed {
            let next = root.url.appendingPathComponent("Installations/" + disk.records[index].record.id.description)
            if let old = disk.records[index].record.directory, old.standardizedFileURL.path != next.standardizedFileURL.path {
                let prior = RetiredLocation(url: old, root: disk.records[index].verifiedRoot)
                disk.records[index].retiredLocations = (disk.records[index].retiredLocations ?? []) + [prior]
            }
            disk.records[index].record.directory = next
        }
    }

    /// Relocation preserves the actual directory, not merely a copied owner marker.
    /// Older v1 indexes are upgraded after checking their existing installation/file identities.
    // A directory descriptor survives atomic replacement of its owner marker
    // or lock. Revalidate both before accepting work and again at publication.
    private func validateManagedRoot(_ root: ModelDirectory) throws {
        try root.validateLocation()
        guard let current = libraryRoot, current.identity.sameNode(root.identity),
              let lock = libraryLock, try root.read("owner.json", maximum: 64) == Data(disk.libraryID.uuidString.utf8)
        else { throw ModelLibraryError.unsafePath("Library identity changed.", presentationCode: "model.failure.otherLibraryLocation") }
        let named = try root.fileIdentity("library.lock")
        guard try named.sameNode(ModelDirectory.identity(lock.descriptor, regular: true))
        else { throw ModelLibraryError.busy("Library lock changed.", presentationCode: "model.failure.downloadSelectionChanged") }
    }

    private func validateRootIdentity(_ root: ModelDirectory) throws {
        let managed = disk.records.filter { $0.record.storage == .managed && $0.control?.fileState != .deleted && $0.deletion == nil }
        guard !managed.isEmpty else { return }
        let rejected = ModelLibraryError.unavailable("所选位置是模型库的副本或已替换的目录。当前仅支持原模型库在同一磁盘卷内移动；原位置和模型记录已保留。", presentationCode: "model.failure.libraryCopyRelocationRejected")
        if let expected = disk.rootIdentity ?? libraryRoot?.identity {
            guard expected.sameNode(root.identity) else { throw rejected }
            return
        }
        // Compatibility with an index written before rootIdentity existed. Copied bytes
        // cannot satisfy any persisted node identity, even on the same filesystem.
        for value in managed {
            if let expected = value.verifiedRoot {
                let directory = try root.child("Installations/" + value.record.id.description)
                guard expected.sameNode(directory.identity) else { throw rejected }
            } else if let expected = value.publicationRoot {
                let installed = "Installations/" + value.record.id.description
                let path = try Self.exists(installed, in: root) ? installed : "Staging/" + value.record.id.description + "/Content"
                guard try expected.sameNode(root.child(path).identity) else { throw rejected }
            } else if !value.files.isEmpty {
                let content = try root.child("Staging/" + value.record.id.description + "/Content")
                for (path, progress) in value.files {
                    guard try progress.identity.sameNode(content.fileIdentity(path)) else { throw rejected }
                }
            }
        }
    }

    private func resolved(_ stored: StoredRecord) throws -> ModelDirectory {
        try requireACERecoveryCleared(for: stored.record.id)
        // A bare directory cannot carry the foreign library's shared lock.
        guard stored.record.storage != .foreignLibrary else { throw ModelLibraryError.unsupportedLocalFiles }
        let directory: ModelDirectory
        if stored.record.storage == .managed {
            guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库所在磁盘不可用。", presentationCode: "model.failure.libraryVolumeUnavailable") }
            try validateManagedRoot(root)
            directory = try root.child("Installations/" + stored.record.id.description)
        } else {
            guard let scope = externalScopes[stored.record.id] else { throw ModelLibraryError.unavailable("模型目录需要重新授权。", presentationCode: "model.failure.modelDirectoryAuthorizationRequired") }
            directory = try ModelDirectory(scope.url)
            try requireExternalLocation(directory)
        }
        guard let identity = stored.verifiedRoot, identity.sameNode(directory.identity) else {
            throw ModelLibraryError.integrity("模型文件已改变或位置不符，请重新校验。", presentationCode: "model.failure.modelFileReverificationRequired")
        }
        let entry = try entry(for: stored.record.id)
        if stored.record.storage == .external {
            let current = try directory.requiredTree(paths: stored.control?.role == .execution || stored.control?.preparationRecipe == ModelACEPreparation.recipe ? Set(stored.verifiedFiles.keys) : Set(entry.files.map(\.path)))
            // Earlier external records tracked the exact root and leaves but no
            // parent map. Rehash those fixed leaves once before adopting parents.
            if stored.control?.role != .execution && (stored.verifiedDirectories?.isEmpty ?? true) && !current.directories.isEmpty {
                let verified = try directory.verifyRequiredInstallation(entry)
                guard verified.files == stored.verifiedFiles,
                      verified == current else {
                    throw ModelLibraryError.integrity("旧模型记录的必要文件已改变，请重新校验。", presentationCode: "model.failure.legacyRecordFilesChanged")
                }
                guard let index = disk.records.firstIndex(where: { $0.record.id == stored.record.id }) else {
                    throw ModelLibraryError.unavailable("模型记录不存在。", presentationCode: "model.failure.modelRecordMissing")
                }
                let previous = disk.records[index].verifiedDirectories
                disk.records[index].verifiedDirectories = verified.directories
                do { try persist() }
                catch {
                    if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                    disk.records[index].verifiedDirectories = previous
                    throw error
                }
            }
            let directories = disk.records.first(where: { $0.record.id == stored.record.id })?.verifiedDirectories ?? [:]
            guard current == ModelRequiredTree(files: stored.verifiedFiles, directories: directories) else {
                throw ModelLibraryError.integrity("模型必要文件或目录已改变，请重新校验。", presentationCode: "model.failure.requiredFileReverificationRequired")
            }
        } else {
            guard try directory.entries(expectedPaths: Set(stored.verifiedFiles.keys)) == stored.verifiedFiles else {
                throw ModelLibraryError.integrity("模型文件已改变或位置不符，请重新校验。", presentationCode: "model.failure.modelFileReverificationRequired")
            }
        }
        return directory
    }
    private func sourceURL(entry: ModelCatalogEntry, file: ModelFile, start: UInt64) -> URL {
        if sourceBaseURL == nil, file.source == .githubRaw {
            return URL(string: "https://raw.githubusercontent.com")!
                .appendingPathComponent(file.sourceRepository ?? entry.repository)
                .appendingPathComponent(file.sourceRevision ?? entry.revision)
                .appendingPathComponent(file.remotePath ?? file.path)
        }
        let base = sourceBaseURL ?? URL(string: "https://huggingface.co")!
        var url = base.appendingPathComponent(file.sourceRepository ?? entry.repository).appendingPathComponent("resolve")
            .appendingPathComponent(file.sourceRevision ?? entry.revision).appendingPathComponent(file.remotePath ?? file.path)
        if sourceBaseURL == nil { url.append(queryItems: [.init(name: "download", value: "true"), .init(name: "d_range", value: String(start))]) }
        return url
    }
    private func setExecutionCopy(_ copy: ModelID?, for id: ModelID) throws {
        let previous = try stored(id)
        mutate(id) { $0.control?.executionCopyID = copy }
        do { try persist(purpose: "executionCopy") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = previous }; throw error
        }
    }

    private func addingBytes(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let (total, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw ModelLibraryError.invalidCatalog("Model size overflow.", presentationCode: "model.failure.modelSizeOverflow") }
        return total
    }

    /// Only credit progress belonging to this installation. A digest shared
    /// by two independent targets does not make those writes share storage.
    private func remainingDownload(_ value: StoredRecord, entry: ModelCatalogEntry) -> UInt64 {
        let id = value.record.id
        let directory: ModelDirectory
        if let published = value.publicationRoot,
           let installation = try? libraryRoot?.child("Installations/" + id.description),
           published.sameNode(installation.identity) {
            directory = installation
        } else if let stage = try? stagingContent(id, create: false) {
            directory = stage
        } else { return entry.totalBytes }
        guard let actual = try? directory.entries(expectedPaths: Set(entry.files.map(\.path))) else { return entry.totalBytes }
        var remaining = entry.totalBytes
        for file in entry.files {
            guard let identity = actual[file.path], identity.size >= 0 else { continue }
            let bytes = UInt64(identity.size)
            if value.verifiedFiles[file.path] == identity, bytes == file.size {
                remaining -= bytes
            } else if let saved = value.files[file.path], saved.completed <= bytes, bytes <= file.size,
                      saved.identity.sameNode(identity), bytes - saved.completed <= Self.chunkBytes,
                      saved.completed < file.size || saved.identity == identity {
                remaining -= saved.completed
            }
        }
        return remaining
    }

    /// Reconstruct from the durable queue, not a second reservation ledger.
    /// A paused, removed or superseded task releases its future writes. Its
    /// actual files have already been charged by fstatvfs. An active transfer
    /// keeps its claim through cancellation drain.
    private func reservedDownloadBytes(excluding: UUID? = nil) throws -> UInt64 {
        var total: UInt64 = 0
        var seen = Set<ModelID>()
        for task in disk.downloads ?? [] where task.id != excluding {
            let transfer = task.state == .queued || task.state == .waitingRetry || task.state.isActive ||
                activeDownload?.task == task.id
            let prepare = task.state == .completed && task.hasPreparationConsent &&
                task.preparedResourceID == nil && task.postActionError == nil
            guard transfer || prepare, isCurrentDownload(task) else { continue }
            let id = task.resourceID.modelID
            guard seen.insert(id).inserted, aceModelRecoveryIssue(id) == nil else { continue }
            let value = try stored(id), entry = try entry(for: id)
            if transfer { total = try addingBytes(total, remainingDownload(value, entry: entry)) }
            guard value.control?.automaticRegistrationRevoked != true, task.postAction == .register,
                  task.hasPreparationConsent || ModelACEPreparation.supports(entry) else { continue }
            if prepare, let child = try preparedChild(of: value), (try? resolved(child)) != nil { continue }
            guard let extra = entry.additionalPreparationBytes else {
                throw ModelLibraryError.unavailable("Preparation accounting is unavailable for this recipe.", presentationCode: "model.failure.preparationUnavailable")
            }
            total = try addingBytes(total, extra)
        }
        return total
    }

    private func requireQueueSpace() throws {
        // The active conversion is already represented by its download when
        // it belongs to this queue. Local writes share the same free space.
        let remaining = conversionBytes
        var onDisk: UInt64 = 0
        if remaining > 0, let device = libraryRoot?.identity.device {
            if let aceStaging {
                onDisk = aceStaging.allocatedConversionBytes(wanLeaf: nil, on: device)
            } else if let (parent, leaf) = wanStaging.withLock({ $0 }) {
                onDisk = parent.allocatedConversionBytes(wanLeaf: leaf, on: device)
            }
        }
        let admitted = max(additionBytes, remaining - min(remaining, onDisk), currentCopy?.totalBytes ?? 0)
        let pending = admitted - min(admitted, currentCopy?.copiedBytes ?? 0)
        let queued = try reservedDownloadBytes(excluding: admitted > 0 || !preparationJobs.isEmpty || acePreparationJob != nil ? downloadPreparationID : nil)
        let total = try addingBytes(pending, queued)
        if total > 0 { try requireSpace(total) }
    }

    private func pendingLocalWrites(_ bytes: UInt64) throws -> UInt64 {
        try addingBytes(bytes, reservedDownloadBytes(excluding: downloadPreparationID))
    }

    private func localRequiredFreeBytes(_ bytes: UInt64) throws -> UInt64 {
        // No new stage for an already published copy. For a new write the
        // queue and local stage share a single metadata allowance.
        guard bytes > 0 else { return 0 }
        return try addingBytes(pendingLocalWrites(bytes), Self.spaceHeadroom)
    }

    private static let spaceHeadroom: UInt64 = 64 * 1024 * 1024

    private func requireLocalSpace(_ bytes: UInt64) throws {
        guard bytes > 0 else { return }
        try requireSpace(pendingLocalWrites(bytes))
    }

    private func requireSpace(_ remaining: UInt64) throws {
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库未配置。", presentationCode: "model.failure.libraryNotConfigured") }
        var status = statvfs()
        guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("检查磁盘空间", presentationCode: "model.fileFailure.checkDiskSpace") }
        let available = availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize)
        let (required, overflow) = remaining.addingReportingOverflow(Self.spaceHeadroom)
        guard !overflow else { throw ModelLibraryError.invalidCatalog("模型总大小溢出。", presentationCode: "model.failure.modelSizeOverflow") }
        guard available >= required else { throw ModelLibraryError.insufficientSpace(required: required, available: available) }
    }
    private func persist(purpose: String = "state", afterRename: (@Sendable () throws -> Void)? = nil) throws {
        if let indexFailure { throw indexFailure }
        disk.revision &+= 1
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        do {
            try checkpoint(purpose + ".beforeWrite")
            let checkpoint = self.checkpoint
            try stateDirectory.atomicWrite(encoder.encode(disk), to: "index.json", afterRename: {
                try checkpoint(purpose + ".afterRename"); try afterRename?()
            })
        }
        catch { queueError = "状态保存失败；队列已停止：" + error.localizedDescription; queueErrorCode = "model.failure.queueStateSaveFailed"; queueErrorArguments = WorkflowIssue.causeArguments(for: error); retryWake?.cancel(); throw error }
    }
    private func requireAdmission() throws {
        if let indexFailure { throw indexFailure }
        if !accepting { throw ModelLibraryError.busy("模型库正在关闭，请等待应用退出。", presentationCode: "model.failure.libraryShuttingDown") }
    }
    private func requireIdleWorker(allowingCleanup: ModelID? = nil, additionOwner: UUID? = nil) throws {
        if (localAddition != nil && localAddition?.id != additionOwner) || !workers.isEmpty || !preparationJobs.isEmpty || copyJob != nil || acePreparationJob != nil || cleanupReservations.contains(where: { $0 != allowingCleanup }) {
            throw ModelLibraryError.busy("请先等待或暂停当前模型操作。", presentationCode: "model.failure.modelOperationBusy")
        }
    }
    private func stored(_ id: ModelID) throws -> StoredRecord {
        if let indexFailure { throw indexFailure }
        guard let result = disk.records.first(where: { $0.record.id == id }) else { throw Self.missingRecord }
        return result
    }
    private func mutate(_ id: ModelID, _ body: (inout StoredRecord) -> Void) {
        if let index = disk.records.firstIndex(where: { $0.record.id == id }) { body(&disk.records[index]); disk.revision &+= 1 }
    }
    private func setState(_ id: ModelID, _ state: ModelInstallationState) {
        mutate(id) { $0.record.state = state; $0.record.error = nil }
        if let active = activeDownload, active.resource == id,
           let index = disk.downloads?.firstIndex(where: { $0.id == active.task }),
           let phase = ModelDownloadState(rawValue: state.rawValue), disk.downloads![index].state.isActive {
            disk.downloads![index].state = phase
        }
    }
    private func requireOffered(_ catalogID: String) throws {
        guard WorkbenchModelAvailability.offers(catalogID: catalogID) else {
            throw ModelLibraryError.unavailable("Model unavailable in this version.", presentationCode: "model.availability.notInThisVersion")
        }
    }

    private func catalogEntry(_ id: String) throws -> ModelCatalogEntry {
        if let indexFailure { throw indexFailure }
        guard let value = catalog.first(where: { $0.id == id }) else { throw ModelLibraryError.invalidCatalog("不支持的模型目录条目。", presentationCode: "model.failure.catalogEntryUnsupported") }; return value
    }
    private func entry(for id: ModelID) throws -> ModelCatalogEntry {
        let value = try stored(id), current = try catalogEntry(value.record.catalogID)
        if Self.ownsLegacyACECode(value), let legacy = try Self.legacyACEInventory(value, current: current) {
            return legacy
        }
        return current
    }

    private static func ownsLegacyACECode(_ value: StoredRecord) -> Bool {
        value.record.catalogID == ModelACEPreparation.catalogID && ModelACEPreparation.legacyCode.contains {
            value.verifiedFiles[$0.path] != nil || value.files[$0.path] != nil
        }
    }

    // A managed installation retains its exact verified tree (including old
    // script inodes). Only the two previously shipped recipes may own them.
    private static func legacyACEInventory(_ value: StoredRecord, current: ModelCatalogEntry) throws -> ModelCatalogEntry? {
        guard current.id == ModelACEPreparation.catalogID,
              current == (try ModelCatalog.entries().first { $0.id == current.id }) else { return nil }
        let recorded = try value.recipeIdentity == recipeIdentity(current) ? value.precedingRecipeIdentity : value.recipeIdentity
        guard let recorded else { return nil }
        let old = ModelACEPreparation.legacyInstallation(current)
        guard try recorded == recipeIdentity(old) || recorded == recipeIdentity(legacyACESourceEntry(old)) else { return nil }
        return old
    }

    private static func isWanTokenizerUpgrade(from recorded: String, to entry: ModelCatalogEntry) throws -> Bool {
        guard let frozen = try ModelCatalog.entries().first(where: { $0.id == "wan21-t2v-1.3b-bf16" }),
              entry == frozen, entry.files.count == 7 else { return false }
        let old = ModelCatalogEntry(id: entry.id, title: entry.title, repository: entry.repository, revision: entry.revision,
            files: Array(entry.files.prefix(3)), workflowProfileID: entry.workflowProfileID,
            workflowIdentity: entry.workflowIdentity, preparation: entry.preparation)
        return try recipeIdentity(old) == recorded
    }

    /// Only the eleven fixed companion-file URLs change. Local paths, bytes,
    /// digests, model identity and preparation are identical; no content rewrite.
    static func legacyACESourceEntry(_ entry: ModelCatalogEntry) -> ModelCatalogEntry {
        let files = entry.files.map { file in
            guard file.sourceRepository == "ACE-Step/Ace-Step1.5", let remote = file.remotePath else { return file }
            return ModelFile(path: file.path, size: file.size, sha256: file.sha256, digestAlgorithm: file.digestAlgorithm,
                sourceRepository: file.sourceRepository, sourceRevision: file.sourceRevision,
                remotePath: "checkpoints/" + remote, source: file.source)
        }
        return .init(id: entry.id, title: entry.title, repository: entry.repository, revision: entry.revision,
            files: files, imageProfile: entry.imageProfile, workflowProfileID: entry.workflowProfileID,
            workflowIdentity: entry.workflowIdentity, preparation: entry.preparation)
    }
    private static func isACESourceCorrection(from recorded: String, to entry: ModelCatalogEntry) throws -> Bool {
        guard entry.id == "ace-step-1.5-xl-sft-f32-no-lm",
              let frozen = try ModelCatalog.entries().first(where: { $0.id == entry.id }), entry == frozen else { return false }
        return try recipeIdentity(legacyACESourceEntry(entry)) == recorded
    }

    static func recipeIdentity(_ entry: ModelCatalogEntry) throws -> String {
        struct Recipe: Encodable {
            let id: String
            let repository: String
            let revision: String
            let files: [ModelFile]
            let preparation: ModelPreparation
            let workflowProfileID: String?
            let workflowIdentity: String?
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let recipe = Recipe(id: entry.id, repository: entry.repository, revision: entry.revision,
                            files: entry.files, preparation: entry.preparation,
                            workflowProfileID: entry.workflowProfileID, workflowIdentity: entry.workflowIdentity)
        return SHA256.hash(data: try encoder.encode(recipe)).map { String(format: "%02x", $0) }.joined()
    }
    private static func exists(_ path: String, in directory: ModelDirectory) throws -> Bool {
        let (parent, name) = try directory.parent(path); defer { Darwin.close(parent) }
        var value = stat()
        if fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw ModelDirectory.failure("检查模型库路径", presentationCode: "model.fileFailure.checkLibraryPath")
    }
    private static func lock(in directory: ModelDirectory, path: String) throws -> (handle: ModelFileHandle, created: Bool) {
        let create = try !exists(path, in: directory)
        let descriptor = try directory.openFile(path, writing: true, create: create)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor); throw ModelLibraryError.busy("模型库正由另一个应用实例使用。", presentationCode: "model.failure.libraryUsedByAnotherApp")
        }
        return (ModelFileHandle(descriptor), create)
    }
    static func validateCatalog(_ entries: [ModelCatalogEntry]) throws {
        guard !entries.isEmpty, Set(entries.map(\.id)).count == entries.count else { throw ModelLibraryError.invalidCatalog("模型目录为空或重复。", presentationCode: "model.failure.catalogEmptyOrDuplicate") }
        for entry in entries {
            guard validRepository(entry.repository), validRevision(entry.revision),
                  !entry.id.isEmpty, !entry.title.isEmpty,
                  !entry.files.isEmpty, entry.files.count <= 16_384,
                  Set(entry.files.map(\.path)).count == entry.files.count else { throw ModelLibraryError.invalidCatalog("模型版本或文件清单无效。", presentationCode: "model.failure.modelVersionOrManifestInvalid") }
            let paths = Set(entry.files.map(\.path))
            var total: UInt64 = 0
            for file in entry.files {
                let parts = try ModelDirectory.parts(file.path)
                let (next, overflow) = total.addingReportingOverflow(file.size)
                total = next
                let digestLength = file.digestAlgorithm == .sha256 ? 64 : 40
                guard file.size > 0, file.size <= UInt64(Int64.max), !overflow, total <= UInt64(Int64.max),
                      file.sha256.count == digestLength, file.sha256.allSatisfy({ $0.isHexDigit }),
                      (file.sourceRepository == nil || validRepository(file.sourceRepository!)),
                      (file.sourceRevision == nil || validRevision(file.sourceRevision!)),
                      validRemotePath(file.remotePath ?? file.path),
                      !(1..<parts.count).contains(where: { paths.contains(parts.prefix($0).joined(separator: "/")) }) else {
                    throw ModelLibraryError.invalidCatalog("模型文件大小、摘要或路径冲突。", presentationCode: "model.failure.modelFileMetadataConflict")
                }
            }
        }
    }
    private static func validRepository(_ repository: String) -> Bool {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." &&
            part.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
                ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 46 || $0 == 95 }
        }
    }
    private static func validRevision(_ revision: String) -> Bool {
        revision.count == 40 && revision.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
    private static func validRemotePath(_ path: String) -> Bool {
        guard (try? ModelDirectory.parts(path)) != nil else { return false }
        return path.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
            ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 46 || $0 == 47 || $0 == 95 }
    }
}

private final class ModelFileHandle: Sendable {
    let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { Darwin.close(descriptor) }
}

private final class ModelScopedLocation: Sendable {
    let url: URL
    let bookmark: Data
    private let selected: URL
    private let active: Bool
    convenience init(_ selected: URL) throws { try self.init(selected, readOnly: false) }
    init(_ selected: URL, readOnly: Bool) throws {
        self.selected = selected
        active = selected.startAccessingSecurityScopedResource()
        do {
            url = try ModelDirectory.canonicalURL(selected)
            _ = try ModelDirectory(url)
            let options: URL.BookmarkCreationOptions = readOnly ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [.withSecurityScope]
            bookmark = try selected.bookmarkData(options: options, includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey], relativeTo: nil)
        } catch { if active { selected.stopAccessingSecurityScopedResource() }; throw error }
    }
    deinit { if active { selected.stopAccessingSecurityScopedResource() } }
    static func restore(_ bookmark: Data, readOnly: Bool = false) throws -> ModelScopedLocation {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        return try ModelScopedLocation(url, readOnly: readOnly)
    }
}

// Resource commands and the single persistent download scheduler share the existing
// library lock, file ledger and atomic index. Views never own these tasks.
extension ModelLibrary {
    private func downloadForResource(_ id: ModelID) -> ModelDownloadTask? {
        guard let owner = disk.records.first(where: { $0.record.id == id })?.control?.downloadOwner else { return nil }
        return (disk.downloads ?? []).first { $0.resourceID.modelID == id && owner.matches($0) }
    }
    private func isCurrentDownload(_ task: ModelDownloadTask) -> Bool {
        guard let value = try? stored(task.resourceID.modelID), value.deletion == nil,
              value.recipeIdentity == task.recipeIdentity, let control = value.control else { return false }
        return ModelResource(record: value.record, control: control).ownsDownload(task)
    }
    /// A menu can outlive both the transfer and the preparation that follows it.
    public struct DownloadCommand: Sendable {
        fileprivate let owner: ModelDownloadOwnership
        fileprivate let attemptID: UUID
        fileprivate let state: ModelDownloadState
        fileprivate let preparing: Bool
        fileprivate let postFailed: Bool

        public init(_ task: ModelDownloadTask) {
            owner = .init(task)
            attemptID = task.attemptID
            state = task.state
            preparing = task.preparationRunning == true
            postFailed = task.postActionError != nil
        }
    }

    private func validateDownloadCommand(_ id: UUID, _ expected: DownloadCommand?, historyOnly: Bool = false) throws {
        if let indexFailure { throw indexFailure }
        guard let expected else { return } // Legacy callers address the current row.
        let task = disk.downloads![try taskIndex(id)]
        guard expected.owner.matches(task), task.attemptID == expected.attemptID, task.state == expected.state,
              expected.preparing == (task.preparationRunning == true),
              expected.postFailed == (task.postActionError != nil) else {
            throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
        }
        // A terminal row may outlive ownership of the files. Only its
        // own exact history can be removed without current file ownership.
        if historyOnly && task.state == .cancelled && !expected.preparing { return }
        guard try stored(task.resourceID.modelID).control?.downloadOwner == expected.owner else {
            throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
        }
    }

    private func taskIndex(_ id: UUID) throws -> Int {
        guard let index = disk.downloads?.firstIndex(where: { $0.id == id }) else {
            throw ModelLibraryError.unavailable("下载任务已不存在。", presentationCode: "model.failure.downloadTaskMissing")
        }
        return index
    }
    private func event(_ id: ModelID, _ action: String, result: String? = nil) {
        mutate(id) {
            if $0.control == nil { $0.control = .init(fileState: .unchecked, origin: .local) }
            $0.control?.events.append(.init(action: action, date: now(), result: result))
            if ($0.control?.events.count ?? 0) > 24 { $0.control?.events.removeFirst() }
        }
    }
    public func enqueueDownloads(_ catalogIDs: [String], postAction: ModelDownloadPostAction = .filesOnly, startIfIdle: Bool = true, prepareAfterDownload: Bool = false, confirmedQueueOnly: Bool? = nil, expectedRoot: UUID? = nil, credentialVersion: UUID? = nil) throws -> [ModelDownloadTask] {
        try checkCredentialVersion(credentialVersion)
        if let expectedRoot, connectionID != expectedRoot || libraryLock == nil {
            throw ModelLibraryError.busy("Library location changed.", presentationCode: "model.failure.downloadSelectionChanged")
        }
        try requireAdmission()
        for id in catalogIDs { try requireOffered(id) }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("请先选择模型库位置。", presentationCode: "model.failure.librarySelectionRequired") }
        try validateManagedRoot(root)
        func existingResource(catalogID: String, recipe: String) -> StoredRecord? {
            disk.records.first { $0.record.storage == .managed && $0.record.catalogID == catalogID &&
                $0.recipeIdentity == recipe && $0.control?.fileState != .deleted && $0.deletion == nil }
        }
        let recipes = try catalogIDs.map { id in
            let entry = try catalogEntry(id)
            return (entry, try Self.recipeIdentity(entry))
        }
        for (entry, recipe) in recipes {
            if let existing = existingResource(catalogID: entry.id, recipe: recipe) { try requireACERecovery(for: existing.record.id) }
        }
        let previous = disk
        let held = snapshot().holdsNewDownloads
        if let confirmedQueueOnly, confirmedQueueOnly != held {
            throw ModelLibraryError.busy("Download intent changed.", presentationCode: "model.failure.downloadSelectionChanged")
        }
        var result: [ModelDownloadTask] = []
        var registerExisting: [ModelResourceID] = []
        do {
        for (entry, recipe) in recipes {
            let catalogID = entry.id
            guard entry.acceptsDownload else { throw ModelLibraryError.unavailable("This fixed recipe accepts local files only.", presentationCode: "model.failure.localRecipeOnly") }
            let existing = existingResource(catalogID: catalogID, recipe: recipe)
            let id: ModelID
            if let existing {
                guard !cleanupReservations.contains(existing.record.id) else { throw ModelLibraryError.busy("这份模型文件正在清理，请稍后重试。", presentationCode: "model.failure.modelCleanupBusy") }
                id = existing.record.id
            } else {
                id = ModelID()
                disk.records.append(StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
                    storage: .managed, state: .queued, availability: .available, downloadedBytes: 0,
                    totalBytes: entry.totalBytes, error: nil, directory: nil, activeLeaseCount: 0,
                    registrationState: .unregistered), recipeIdentity: recipe,
                    control: .init(fileState: .partial, origin: .download)))
                if postAction == .register, ModelACEPreparation.supports(entry) {
                    mutate(id) { $0.control?.weightPreparationConsent = ModelACEPreparation.recipe }
                }
            }
            if let deadline = try stored(id).control?.retryNotBefore, deadline > now() {
                throw ModelLibraryError.busy("来源要求等待至 \(deadline.formatted()) 后再试。", presentationCode: "model.failure.sourceRetryDeadline", arguments: ["date": String(describing: deadline.formatted())])
            }
            if let current = downloadForResource(id), !current.state.isTerminal {
                result.append(current); continue
            }
            if try stored(id).control?.fileState == .verified {
                if postAction == .register { registerExisting.append(.init(rawValue: id.rawValue)) }
                if let prior = downloadForResource(id) { result.append(prior) }
                continue // do not invent another successful download for existing files
            }
            var task = ModelDownloadTask(resourceID: .init(rawValue: id.rawValue), catalogID: catalogID, recipeIdentity: recipe, postAction: postAction, createdAt: now(), acquisitionSnapshot: try .init(entry: entry, recipeIdentity: recipe))
            if prepareAfterDownload, postAction == .register, entry.preparation != .none {
                guard entry.additionalPreparationBytes != nil else {
                    throw ModelLibraryError.unavailable("Preparation accounting is unavailable for this recipe.", presentationCode: "model.failure.preparationUnavailable")
                }
                task.preparationConsent = recipe
            }
            disk.downloads = (disk.downloads ?? []) + [task]; result.append(task)
            mutate(id) { $0.control?.downloadOwner = .init(task); if postAction == .register { $0.control?.automaticRegistrationRevoked = false } }
            event(id, "downloadRequested")
        }
        if startIfIdle, !held, disk.queueState == .waitingForResume { disk.queueState = .running }
        if disk.downloads?.count != previous.downloads?.count { try requireQueueSpace() }
        try persist(purpose: "enqueue")
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk = previous; throw error
        }
        for id in registerExisting { try registerResource(id) }
        scheduleDownloads()
        return result
    }
    public func registerResource(_ resource: ModelResourceID) throws { try registerResource(resource, clearingTask: nil) }
    private func registerResource(_ resource: ModelResourceID, clearingTask: UUID?) throws {
        try requireAdmission()
        let id = resource.modelID
        try requireACERecovery(for: id)
        let value = try stored(id)
        try requireOffered(value.record.catalogID)
        guard value.deletion == nil, value.control?.role != .execution, value.control?.fileState == .verified, value.record.state == .installed else {
            throw ModelLibraryError.unavailable("文件须完整校验并完成必要准备，才能登记。", presentationCode: "model.failure.registrationPrerequisites")
        }
        let read = value.record.storage == .foreignLibrary ? try openForeignRecord(value) : nil
        defer { withExtendedLifetime(read) {} }
        if read == nil { _ = try resolved(value) }
        let previous = try stored(id), previousTasks = disk.downloads
        mutate(id) { $0.record.registrationState = .registered; $0.control?.automaticRegistrationRevoked = false }
        event(id, "registered")
        if let clearingTask { disk.downloads![try taskIndex(clearingTask)].postActionError = nil }
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            // Roll back the event together with registration. A later unrelated
            // save must not persist a success event for this failed command.
            mutate(id) { $0 = previous }; disk.downloads = previousTasks; throw error
        }
    }
    /// Confirmation sheets hold a value snapshot. Validate its owner, file
    /// state, verification, location and generation in the actor at mutation
    /// time. An automatic retry can publish a new copy under the same ID.
    private func requireReviewedResource(_ id: ModelResourceID, _ expected: ModelResource?) throws {
        guard let expected else { return }
        // Checking or registering an already registered copy can append a
        // receipt without replacing its installation. Do not block a user's
        // explicit revocation because that check just completed.
        func identity(_ resource: ModelResource) -> ModelResourceControl {
            var value = resource.control
            value.lastAccessCheck = nil
            value.lastVerified = nil
            value.events = []
            value.automaticRegistrationRevoked = value.automaticRegistrationRevoked == true
            return value
        }
        guard expected.id == id, let current = snapshot().resources.first(where: { $0.id == id }),
              current.record == expected.record, identity(current) == identity(expected) else {
            throw ModelLibraryError.busy("Resource changed.", presentationCode: "model.failure.downloadResourceChanged")
        }
    }

    public func unregister(_ id: ModelID, expected: ModelResource? = nil) throws {
        try requireAdmission(); try requireACERecovery(for: id); try settlePreparedPublication(for: id)
        try requireReviewedResource(.init(rawValue: id.rawValue), expected)
        let value = try stored(id)
        guard !leases.values.contains(where: { $0.modelID == id }), workers[id] == nil,
              preparationJobs[id] == nil, currentCopy?.sourceID != id else {
            throw ModelLibraryError.busy("该资源正在使用、排队或准备，不能解除登记。", presentationCode: "model.failure.unregistrationBusy")
        }
        mutate(id) { $0.record.registrationState = .unregistered; $0.control?.automaticRegistrationRevoked = true }
        event(id, "unregistered")
        do { try persist() }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = value }; throw error
        }
    }
    private func matchesRevision(_ reference: ModelReference, _ value: StoredRecord) throws -> Bool {
        let entry = try entry(for: value.record.id)
        let exactPitchContent = ModelCatalog.isPitch(entry) && value.record.revision == ModelCatalog.pitchSourceRevision
            && value.control?.role != .execution && reference.revision == PitchAnalysisRequest.modelSHA256
        return exactPitchContent || reference.revision == (value.control?.executionRevision ?? value.record.revision)
    }

    // Include offline and revoked rows. Filtering by availability or by the
    // currently held lease lets a legacy reference follow a different disk.
    private func knownResource(_ reference: ModelReference, physical: ModelFileIdentity?) throws -> StoredRecord? {
        let path = reference.directory.standardizedFileURL.path
        if let id = reference.installationID {
            guard let selected = disk.records.first(where: { $0.record.id.rawValue == id }),
                  selected.record.directory?.standardizedFileURL.path == path else {
                throw ModelLibraryError.unavailable("Installation changed.", presentationCode: "state.failure.modelInstallationChangedOrRemoved")
            }
            return selected
        }
        let matches = disk.records.filter {
            $0.record.directory?.standardizedFileURL.path == path ||
                (physical != nil && $0.verifiedRoot?.sameNode(physical!) == true)
        }
        if disk.records.contains(where: { value in
            (value.retiredLocations ?? []).contains { prior in
                // A library reconnect can normalize a directory URL (e.g. its
                // trailing slash) without changing the installation at all.
                // Ignore only this record's own identical location and root.
                let oldPath = prior.url.standardizedFileURL.path
                if value.record.storage == .managed, oldPath == path,
                   value.record.directory?.standardizedFileURL.path == path,
                   let current = value.verifiedRoot, prior.root?.sameNode(current) == true { return false }
                return oldPath == path || (physical.map { prior.root?.sameNode($0) == true } ?? false)
            }
        }) {
            throw ModelLibraryError.unavailable("This resource location was retired. Select the registered copy explicitly.", presentationCode: "model.failure.resourceLocationRetired")
        }
        guard matches.count > 1 else { return matches.first }
        let compatible = try matches.filter { try matchesRevision(reference, $0) }
        guard let match = compatible.first else {
            throw ModelLibraryError.unavailable("Version mismatch.", presentationCode: "model.failure.knownResourceRevisionMismatch")
        }
        guard compatible.count == 1 else {
            throw ModelLibraryError.unavailable("Select the installation again.", presentationCode: "modelManagement.multipleFiles")
        }
        return match
    }

    /// Old URL caches must obey revocation too. Locate the exact known copy first;
    /// a missing/stale revision is never an escape from that copy's registration.
    public func acquireKnownResource(_ reference: ModelReference) throws -> ModelUsageLease? {
        try requireAdmission()
        guard reference.directory.isFileURL, reference.directory.path.hasPrefix("/") else {
            throw ModelLibraryError.unsafePath("A local model folder is required.", presentationCode: "model.failure.absoluteDirectoryRequired")
        }
        let url = reference.directory.standardizedFileURL
        // Do not probe a private installation before restoring its root
        // capability and obtaining the lock. Unknown private URLs must not
        // fall through to the adapter's ordinary unregistered-file path.
        let privatePath = url.pathComponents.contains { $0.lowercased() == ".d-model-library" }
        let physical = privatePath || reference.installationID != nil ? nil : (try? ModelDirectory(url).identity)
        guard let value = try knownResource(reference, physical: physical) else {
            let canonical = privatePath ? nil : (try? ModelDirectory.canonicalURL(url))
            guard !privatePath, canonical?.pathComponents.contains(where: { $0.lowercased() == ".d-model-library" }) != true else {
                throw ModelLibraryError.unsafePath("Select the source library.", presentationCode: "modelManagement.local.chooseLibraryRoot")
            }
            return nil
        }
        guard try matchesRevision(reference, value) else {
            try requireACERecovery(for: value.record.id, allowingFinalization: true)
            throw ModelLibraryError.unavailable("已知模型资源的版本引用不符。", presentationCode: "model.failure.knownResourceRevisionMismatch")
        }
        do { return try acquire(value.record.id) }
        catch let issue as ModelLibraryError { throw issue }
        catch is CancellationError { throw CancellationError() }
        catch where value.record.storage == .foreignLibrary {
            throw ModelLibraryError.unavailable(error.localizedDescription, presentationCode: "state.failure.modelInstallationChangedOrRemoved")
        }
    }
    public func clearDownloadHistory(_ ids: Set<UUID>, expected: DownloadCommand? = nil) throws {
        try requireAdmission()
        for id in ids {
            try validateDownloadCommand(id, expected)
            guard (disk.downloads ?? []).first(where: { $0.id == id })?.state.isTerminal == true, activeDownload?.task != id,
                  downloadPreparationID != id,
                  !(disk.downloads ?? []).contains(where: { $0.id == id && cleanupReservations.contains($0.resourceID.modelID) }) else {
                throw ModelLibraryError.busy("只能清除已完成、失败或取消的下载记录。", presentationCode: "model.failure.historyClearStateInvalid")
            }
        }
        let previous = disk.downloads
        disk.downloads?.removeAll { ids.contains($0.id) }
        do { try persist() } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk.downloads = previous; throw error
        }
    }
    @discardableResult public func continueWanTokenizerUpgrade(_ resource: ModelResourceID, expected: ModelResource? = nil) throws -> ModelDownloadTask {
        let value = try stored(resource.modelID)
        if let expected {
            guard expected.id == resource, expected.control.downloadOwner == value.control?.downloadOwner,
                  expected.record.state == value.record.state else {
                throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
            }
        }
        guard value.needsWanTokenizerUpgrade == true, value.control?.requiresTokenizerUpgrade == true,
              value.control?.role != .execution, let old = value.precedingRecipeIdentity,
              try Self.isWanTokenizerUpgrade(from: old, to: entry(for: resource.modelID)) else {
            throw ModelLibraryError.unavailable("该资源没有待补齐的分词资源。", presentationCode: "model.failure.tokenizerUpgradeNotPending")
        }
        return try continuePartial(resource, resumeQueue: false)
    }
    @discardableResult public func continuePartial(_ resource: ModelResourceID, postAction: ModelDownloadPostAction? = nil, resumeQueue: Bool = true) throws -> ModelDownloadTask {
        try requireAdmission()
        try requireACERecovery(for: resource.modelID)
        let value = try stored(resource.modelID)
        try requireOffered(value.record.catalogID)
        guard !cleanupReservations.contains(resource.modelID), value.record.storage == .managed, value.deletion == nil, value.control?.fileState != .deleted else {
            throw ModelLibraryError.unavailable("该资源没有可继续的受管理下载。", presentationCode: "model.failure.managedDownloadNotResumable")
        }
        if let deadline = value.control?.retryNotBefore, deadline > now() {
            throw ModelLibraryError.busy("来源要求等待至 \(deadline.formatted()) 后再试。", presentationCode: "model.failure.sourceRetryDeadline", arguments: ["date": String(describing: deadline.formatted())])
        }
        if let current = downloadForResource(resource.modelID), current.state.isActive { return current }
        // The cancelling worker still needs its original generation to drain.
        guard activeDownload?.resource != resource.modelID else {
            throw ModelLibraryError.busy("队列仍在暂停，请等待写入结束。", presentationCode: "model.failure.queuePauseInProgress")
        }
        let previous = disk
        do {
        let index: Int
        if let current = downloadForResource(resource.modelID), !current.state.isTerminal {
            index = try taskIndex(current.id)
            if let earliest = current.earliestRetry, earliest > now() {
                throw ModelLibraryError.busy("来源要求等待至 \(earliest.formatted()) 后再试。", presentationCode: "model.failure.sourceResumeDeadline", arguments: ["date": String(describing: earliest.formatted())])
            }
            // A held queue may not dispatch immediately. Invalidate commands
            // from before resume even if the task returns to the same phase.
            disk.downloads![index].generation = UUID()
            disk.downloads![index].state = .queued
            disk.downloads![index].automaticRetries = 0
            disk.downloads![index].earliestRetry = nil
        } else {
            var task = ModelDownloadTask(resourceID: resource, catalogID: value.record.catalogID,
                recipeIdentity: value.recipeIdentity!, postAction: postAction ?? downloadForResource(resource.modelID)?.postAction ?? .filesOnly, createdAt: now(),
                acquisitionSnapshot: downloadForResource(resource.modelID)?.acquisitionSnapshot)
            if let previous = downloadForResource(resource.modelID), previous.hasPreparationConsent,
               previous.recipeIdentity == task.recipeIdentity, task.postAction == .register {
                task.preparationConsent = previous.preparationConsent
            }
            if value.control?.fileState == .verified { task.state = .completed; task.completedAt = now() }
            if let earliest = downloadForResource(resource.modelID)?.earliestRetry, earliest > now() {
                throw ModelLibraryError.busy("来源要求等待至 \(earliest.formatted()) 后再试。", presentationCode: "model.failure.sourceResumeDeadline", arguments: ["date": String(describing: earliest.formatted())])
            }
            disk.downloads = (disk.downloads ?? []) + [task]; index = disk.downloads!.count - 1
        }
        let owner = ModelDownloadOwnership(disk.downloads![index])
        mutate(resource.modelID) { $0.control?.downloadOwner = owner }
        if resumeQueue { disk.queueState = .running }
        if disk.downloads![index].state == .queued { setState(resource.modelID, .queued) }
        try requireQueueSpace()
        try persist(); if resumeQueue { queueError = nil }
        let task = disk.downloads![index]
        if task.state == .completed { finishPostAction(task.id) }
        scheduleDownloads(); return task
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk = previous; throw error
        }
    }
    /// A row owns an exact attempt. It may enqueue only that request, never resume
    /// a globally paused queue or silently target a newer attempt on the same files.
    @discardableResult public func continueDownload(_ id: UUID, expectedGeneration: UUID, queueOnly: Bool? = nil, expected: DownloadCommand? = nil, credentialVersion: UUID? = nil) throws -> ModelDownloadTask {
        try checkCredentialVersion(credentialVersion)
        try validateDownloadCommand(id, expected)
        let task = disk.downloads![try taskIndex(id)]
        guard task.generation == expectedGeneration, downloadForResource(task.resourceID.modelID)?.id == id,
              [.paused, .failed, .cancelled].contains(task.state) else {
            throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
        }
        let resource = try stored(task.resourceID.modelID)
        if let control = resource.control, isCurrentDownload(task),
           ModelResource(record: resource.record, control: control).needsCompletionReceipt(task) {
            // Only this installed attempt is acknowledged. Queue-wide admission
            // would also charge for (or resume) unrelated paused downloads.
            try requireAdmission()
            try requireIdleWorker()
            if let libraryRoot { try validateManagedRoot(libraryRoot) }
            _ = try resolved(resource)
            let previous = disk
            let index = try taskIndex(id)
            disk.downloads![index].state = .completed
            disk.downloads![index].completedAt = now()
            disk.downloads![index].error = nil
            do { try persist(purpose: "completion") }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                disk = previous
                throw error
            }
            finishPostAction(id)
            return disk.downloads![try taskIndex(id)]
        }
        guard resource.control?.fileState != .verified,
              ![.installed, .preparationRequired].contains(resource.record.state) else {
            throw ModelLibraryError.busy("模型文件已经完成；请到模型管理查看，不会重新开始旧下载记录。", presentationCode: "model.failure.completedDownloadNotRestarted")
        }
        // Capture the row label at render time. A later queue command must
        // never turn “enqueue only” into permission to transfer bytes.
        if let queueOnly, queueOnly != (disk.queueState != .running || queueError != nil) {
            throw ModelLibraryError.busy("Download intent changed.", presentationCode: "model.failure.downloadSelectionChanged")
        }
        return try continuePartial(task.resourceID, postAction: task.postAction, resumeQueue: false)
    }
    public func restartDownload(_ id: UUID, expectedGeneration: UUID, expected: DownloadCommand? = nil,
                                credentialVersion: UUID? = nil) async throws {
        try checkCredentialVersion(credentialVersion)
        try validateDownloadCommand(id, expected)
        try requireAdmission()
        let task = disk.downloads![try taskIndex(id)]
        guard task.generation == expectedGeneration, downloadForResource(task.resourceID.modelID)?.id == id,
              task.state == .failed || task.state == .cancelled,
              !cleanupReservations.contains(task.resourceID.modelID) else {
            throw ModelLibraryError.busy("下载任务已改变；未停止或清理其他任务。", presentationCode: "model.failure.downloadCommandStale")
        }
        if expected != nil { try requireIdleWorker() }
        try await restart(task.resourceID.modelID, resumeQueue: false)
    }
    public func retryDownloadRegistration(_ id: UUID, expectedGeneration: UUID, expected: DownloadCommand? = nil,
                                          committed: (@Sendable (ModelDownloadTask) -> Void)? = nil) throws {
        try validateDownloadCommand(id, expected)
        try requireAdmission()
        let index = try taskIndex(id), task = disk.downloads![index]
        try requireOffered(task.catalogID)
        guard task.generation == expectedGeneration, downloadForResource(task.resourceID.modelID)?.id == id,
              task.state == .completed, task.postAction == .register,
              expected == nil || (task.postActionError != nil && task.preparationRunning != true),
              !cleanupReservations.contains(task.resourceID.modelID) else { throw ModelLibraryError.busy("下载记录已改变。", presentationCode: "model.failure.downloadRecordChanged") }
        if task.hasPreparationConsent {
            try requireIdleWorker()
            try requireACERecovery(for: task.resourceID.modelID)
            // Retain the transfer attempt and the registration intent, but give
            // the next preparation its own generation before accepting a stop.
            guard downloadPreparedValidator != nil else {
                throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
            }
            let previous = disk
            disk.downloads![index].generation = UUID()
            let owner = ModelDownloadOwnership(disk.downloads![index])
            mutate(task.resourceID.modelID) { $0.control?.downloadOwner = owner }
            disk.downloads![index].postActionError = nil
            do {
                if try preparedChild(of: stored(task.resourceID.modelID)) == nil { try requireQueueSpace() }
                try persist(purpose: "retryPreparation")
            }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error {
                    committed?(disk.downloads![index])
                    throw error
                }
                disk = previous; throw error
            }
            committed?(disk.downloads![index])
            do { try startDownloadPreparation(disk.downloads![index]) }
            catch { retainDownloadPreparationFailure(id, error: error); throw error }
        } else { try registerResource(task.resourceID, clearingTask: id) }
    }

    public func deleteDownload(_ id: UUID, expectedGeneration: UUID, cleanupPartial: Bool = false, expected: DownloadCommand? = nil) async throws {
        try validateDownloadCommand(id, expected, historyOnly: !cleanupPartial)
        try requireAdmission()
        let captured = disk.downloads![try taskIndex(id)]
        let resource = captured.resourceID
        guard captured.generation == expectedGeneration else { throw ModelLibraryError.busy("下载任务已改变，请重新查看。", presentationCode: "model.failure.downloadReviewRequired") }
        if cleanupPartial { try requireACERecovery(for: resource.modelID) }
        guard !cleanupReservations.contains(resource.modelID) else { throw ModelLibraryError.busy("这项任务正在处理文件。", presentationCode: "model.failure.downloadFilesBusy") }
        cleanupReservations.insert(resource.modelID)
        defer { cleanupReservations.remove(resource.modelID); scheduleDownloads() }
        func validatePartial() throws {
            let current = disk.downloads![try taskIndex(id)], value = try stored(resource.modelID)
            guard current.resourceID == resource, current.recipeIdentity == captured.recipeIdentity,
                  current.generation == captured.generation, current.attemptID == captured.attemptID,
                  downloadForResource(resource.modelID)?.id == captured.id, current.state != .completed, value.record.storage == .managed,
                  ([.partial, .invalid, .deleted].contains(value.control?.fileState) && value.deletion == nil ||
                   value.control?.fileState == .deleting && value.deletion?.path == "Staging/" + resource.modelID.description + "/Content"),
                  !leases.values.contains(where: { $0.modelID == resource.modelID }),
                  !(disk.downloads ?? []).contains(where: { $0.id != id && $0.resourceID == resource && !$0.state.isTerminal }),
                  let root = libraryRoot,
                  !(try Self.exists("Installations/" + resource.modelID.description, in: root)) else {
                throw ModelLibraryError.busy("文件已完成、正在使用或状态已改变。未删除文件或记录，请重新查看。", presentationCode: "model.failure.downloadDeletionRejected")
            }
        }
        if cleanupPartial { try validatePartial() }
        if !captured.state.isTerminal { try await stopDownload(id, state: .cancelled) }
        if cleanupPartial {
            try validatePartial()
            do { try await deleteOwnedCopy(resource) }
            catch { throw ModelLibraryError.storage("未完成文件清理尚未完成，下载记录已保留。\n" + error.localizedDescription, presentationCode: "model.failure.partialCleanupIncomplete") }
        }
        // clearDownloadHistory also rejects our reservation. Remove only our own
        // reservation after all writes and optional cleanup have ended.
        cleanupReservations.remove(resource.modelID)
        do { try clearDownloadHistory([id]) } catch {
            guard cleanupPartial else { throw error }
            if case ModelAtomicWriteError.publishedButUnsynced = error {
                throw ModelLibraryError.storage("未完成文件已清理；记录删除后的同步未完成，请重新查看。\n" + error.localizedDescription, presentationCode: "model.failure.deletedHistorySyncIncomplete")
            }
            throw ModelLibraryError.storage("未完成文件已清理，下载记录尚未删除。请重试删除记录。\n" + error.localizedDescription, presentationCode: "model.failure.partialHistoryRemovalIncomplete")
        }
    }
    public func moveWaitingDownload(_ id: UUID, before next: UUID?, expected: DownloadCommand? = nil) throws {
        try validateDownloadCommand(id, expected)
        try requireAdmission()
        let index = try taskIndex(id), value = disk.downloads![index]
        guard value.state == .queued, value.attempts == 0 else { throw ModelLibraryError.busy("只有未开始的等待项可排序。", presentationCode: "model.failure.reorderWaitingOnly") }
        if let next {
            let other = disk.downloads![try taskIndex(next)]
            guard other.id != id, other.state == .queued, other.attempts == 0 else { throw ModelLibraryError.busy("目标不是未开始的等待项。", presentationCode: "model.failure.reorderTargetStarted") }
        }
        disk.downloads!.remove(at: index)
        let destination = next.flatMap { next in disk.downloads!.firstIndex { $0.id == next } } ?? disk.downloads!.endIndex
        disk.downloads!.insert(value, at: destination); try persist()
    }
    public func pauseDownload(_ id: UUID, expected: DownloadCommand? = nil) async throws {
        try validateDownloadCommand(id, expected)
        try await stopDownload(id, state: .paused)
    }
    public func cancelDownload(_ id: UUID, keepPartial: Bool = true, expected: DownloadCommand? = nil) async throws {
        try validateDownloadCommand(id, expected)
        if downloadPreparationID == id, let addition = localAddition {
            try requireAdmission()
            // The download is complete. Cancellation stops only preparation;
            // completed raw files and the original explicit intent are retained.
            addition.job.cancel()
            _ = await addition.job.result
            return
        }
        let resource = disk.downloads![try taskIndex(id)].resourceID
        func requireDisposablePartial() throws {
            let value = try stored(resource.modelID)
            guard value.record.storage == .managed, value.deletion == nil,
                  value.control?.fileState == .partial || value.control?.fileState == .invalid,
                  let root = libraryRoot, downloadForResource(resource.modelID)?.id == id,
                  !(try Self.exists("Installations/" + resource.modelID.description, in: root)) else {
                throw ModelLibraryError.busy("Published or changed files cannot be discarded.",
                                              presentationCode: "model.failure.downloadDeletionRejected")
            }
        }
        if !keepPartial {
            try requireACERecovery(for: resource.modelID)
            try requireDisposablePartial()
            guard cleanupReservations.insert(resource.modelID).inserted else {
                throw ModelLibraryError.busy("Busy.", presentationCode: "model.failure.downloadFilesBusy")
            }
        }
        defer { if !keepPartial { cleanupReservations.remove(resource.modelID); scheduleDownloads() } }
        try await stopDownload(id, state: .cancelled)
        if !keepPartial {
            let task = disk.downloads![try taskIndex(id)]
            guard task.state == .cancelled, downloadForResource(resource.modelID)?.id == id else {
                throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
            }
            try requireDisposablePartial()
            try await deleteOwnedCopy(task.resourceID)
        }
    }
    private func stopDownload(_ id: UUID, state: ModelDownloadState) async throws {
        try requireAdmission()
        let index = try taskIndex(id), task = disk.downloads![index]
        guard !task.state.isTerminal else { throw ModelLibraryError.busy("该任务已经结束。", presentationCode: "model.failure.taskAlreadyFinished") }
        disk.downloads![index].state = state
        let worker = workers[task.resourceID.modelID]
        worker?.cancel()
        retryWake?.cancel(); retryWake = nil
        var failure: (any Error)?
        do { try persist() } catch { failure = error }
        await worker?.value
        if let failure { throw failure }
        scheduleDownloads()
    }
    public func pauseQueue() async throws {
        try requireAdmission()
        disk.queueState = .paused; queuePausing = true
        retryWake?.cancel(); retryWake = nil
        let worker = activeDownload.flatMap { workers[$0.resource] }
        let preparation = downloadPreparationID == nil ? nil : localAddition?.job
        worker?.cancel(); preparation?.cancel()
        var failure: (any Error)?
        do { try persist() } catch { failure = error }
        await worker?.value
        _ = await preparation?.result
        queuePausing = false
        if let failure { throw failure }
    }
    public func resumeQueue(includePaused: Bool = false) throws {
        try requireAdmission()
        guard !queuePausing else { throw ModelLibraryError.busy("队列仍在暂停，请等待写入结束。", presentationCode: "model.failure.queuePauseInProgress") }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        try validateManagedRoot(root)
        let previous = disk
        do {
            if includePaused {
                let before = try reservedDownloadBytes()
                for index in (disk.downloads ?? []).indices where disk.downloads![index].state == .paused {
                    guard isCurrentDownload(disk.downloads![index]) else { continue }
                    guard activeDownload?.task != disk.downloads![index].id else {
                        throw ModelLibraryError.busy("队列仍在暂停，请等待写入结束。", presentationCode: "model.failure.queuePauseInProgress")
                    }
                    let id = disk.downloads![index].resourceID.modelID
                    guard aceModelRecoveryIssue(id) == nil else { continue }
                    let deadline = max(disk.downloads![index].earliestRetry ?? .distantPast, try stored(id).control?.retryNotBefore ?? .distantPast)
                    disk.downloads![index].generation = UUID()
                    let owner = ModelDownloadOwnership(disk.downloads![index])
                    mutate(id) { $0.control?.downloadOwner = owner }
                    disk.downloads![index].state = deadline > now() ? .waitingRetry : .queued
                    disk.downloads![index].earliestRetry = deadline > now() ? deadline : nil
                    setState(id, .queued)
                }
                // Roll back the entire reactivation rather than charging the
                // older jobs for space requested by a newly unpaused job.
                if try reservedDownloadBytes() > before { try requireQueueSpace() }
            }
            disk.queueState = .running
            try persist()
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk = previous; throw error
        }
        queueError = nil; scheduleDownloads()
    }
    private func scheduleDownloads() {
        retryWake?.cancel(); retryWake = nil
        guard accepting, localAddition == nil, queueError == nil, disk.queueState == .running, workers.isEmpty,
              preparationJobs.isEmpty, copyJob == nil, acePreparationJob == nil, cleanupReservations.isEmpty else { return }
        while let task = disk.downloads?.first(where: {
            isCurrentDownload($0) && $0.state == .completed &&
                $0.hasPreparationConsent && $0.preparedResourceID == nil && $0.postActionError == nil
        }) {
            do { try startDownloadPreparation(task) }
            catch { retainDownloadPreparationFailure(task.id, error: error) }
            // A failed secondary phase must not redownload or block unrelated work.
            if localAddition != nil || queueError != nil { return }
        }
        let currentTime = now()
        if let index = disk.downloads?.firstIndex(where: {
            isCurrentDownload($0) && aceModelRecoveryIssue($0.resourceID.modelID) == nil &&
                ($0.state == .queued || ($0.state == .waitingRetry && ($0.earliestRetry ?? .distantFuture) <= currentTime))
        }) {
            let task = disk.downloads![index], id = task.resourceID.modelID
            let previous = disk
            do {
                guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用，队列等待重新定位。", presentationCode: "model.failure.queueDriveUnavailable") }
                try validateManagedRoot(root)
                let record = try stored(id)
                guard record.deletion == nil, record.control?.fileState != .deleted, record.recipeIdentity == task.recipeIdentity,
                      record.control?.downloadOwner?.matches(task) == true else {
                    throw ModelLibraryError.integrity("下载资源已改变。", presentationCode: "model.failure.downloadResourceChanged")
                }
                disk.downloads![index].state = .downloading
                disk.downloads![index].attemptID = UUID(); disk.downloads![index].generation = UUID()
                disk.downloads![index].attempts += 1
                disk.downloads![index].earliestRetry = nil
                let owner = ModelDownloadOwnership(disk.downloads![index])
                mutate(id) { $0.control?.downloadOwner = owner }
                try persist(purpose: "dispatch")
                let started = disk.downloads![index]
                activeDownload = (started.id, started.attemptID, started.generation, id)
                launchInstallation(id)
            } catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error {
                    // No worker was started. Keep the published identity, but make
                    // explicit queue recovery able to persist and dispatch it again.
                    disk.downloads![index].state = .queued
                } else { disk = previous }
                queueError = "队列等待处理：" + error.localizedDescription; queueErrorCode = "model.failure.queueWaiting"; queueErrorArguments = WorkflowIssue.causeArguments(for: error); disk.revision &+= 1
            }
            return
        }
        if let next = disk.downloads?.filter({ isCurrentDownload($0) && $0.state == .waitingRetry && aceModelRecoveryIssue($0.resourceID.modelID) == nil }).compactMap(\.earliestRetry).min() {
            let sleepUntil = self.sleepUntil
            retryWake = Task { [weak self] in
                do { try await sleepUntil(next) }
                catch { return }
                await self?.scheduleDownloads()
            }
        }
    }
    private func finishDownload(_ taskID: UUID, attempt: UUID, generation: UUID, error: (any Error)?) {
        guard let active = activeDownload, active.task == taskID, active.attempt == attempt, active.generation == generation,
              let index = disk.downloads?.firstIndex(where: { $0.id == taskID && $0.attemptID == attempt && $0.generation == generation && $0.resourceID.modelID == active.resource }) else { return }
        let id = active.resource
        if [.paused, .cancelled].contains(disk.downloads![index].state) {
            setState(id, .paused)
        } else if let error {
            if error is CancellationError {
                disk.downloads![index].state = queuePausing || !accepting ? .queued : .paused
                setState(id, .paused)
            } else {
                let message = error.localizedDescription
                disk.downloads![index].error = message
                let issue = WorkflowIssue.presentation(for: error)
                let system = error as NSError
                let outOfSpace = (system.domain == NSPOSIXErrorDomain && system.code == Int(ENOSPC)) ||
                    (system.domain == NSCocoaErrorDomain && system.code == CocoaError.fileWriteOutOfSpace.rawValue)
                disk.downloads![index].errorCode = outOfSpace ? "modelRecovery.space" : issue?.code ?? "modelManagement.operationFailed"
                disk.downloads![index].errorArguments = outOfSpace ? ["systemCode": String(system.code)] : issue?.arguments
                disk.downloads![index].spaceFailure = ModelSpaceFailure(error: error)
                if disk.downloads![index].firstError == nil {
                    disk.downloads![index].firstError = message
                    disk.downloads![index].firstErrorCode = disk.downloads![index].errorCode
                    disk.downloads![index].firstErrorArguments = disk.downloads![index].errorArguments
                    disk.downloads![index].firstSpaceFailure = ModelSpaceFailure(error: error)
                }
                disk.downloads![index].state = .failed
                if let deadline = (error as? ModelTransientDownloadError)?.retryAfter {
                    disk.downloads![index].earliestRetry = deadline
                    mutate(id) { value in
                        let previous = value.control?.retryNotBefore ?? .distantPast
                        value.control?.retryNotBefore = max(previous, deadline)
                    }
                }
                if let transient = error as? ModelTransientDownloadError, disk.downloads![index].automaticRetries < 3 {
                    let count = disk.downloads![index].automaticRetries
                    let deadline = max(now().addingTimeInterval([2.0, 5.0, 15.0][count]), transient.retryAfter ?? .distantPast)
                    disk.downloads![index].earliestRetry = deadline
                    if deadline.timeIntervalSince(now()) <= 3600 {
                        disk.downloads![index].automaticRetries += 1
                        disk.downloads![index].state = .waitingRetry
                    }
                }
                setState(id, .failed)
                mutate(id) { $0.record.retainFailure(error) }
            }
        } else {
            disk.downloads![index].state = .completed; disk.downloads![index].completedAt = now()
            disk.downloads![index].error = nil
            event(id, "downloadCompleted")
        }
        var saved = false
        do { try persist(purpose: "completion"); saved = true }
        catch {
            if disk.downloads![index].state == .completed {
                disk.downloads![index].state = .paused
                disk.downloads![index].completedAt = nil
                disk.downloads![index].error = "文件已保留；完成状态保存未获确认，请继续核验。"; disk.downloads![index].errorCode = "model.failure.completionSaveUnconfirmed"
            }
        }
        workers.removeValue(forKey: id); activeDownload = nil
        if saved, disk.downloads![index].state == .completed { finishPostAction(taskID) }
        scheduleDownloads()
    }
    private func finishPostAction(_ id: UUID) {
        guard let index = try? taskIndex(id), disk.downloads![index].state == .completed,
              disk.downloads![index].postAction == .register else { return }
        // A verified raw format awaiting preparation is a real library item,
        // not a failed registration and not an executable installation.
        let resource = disk.downloads![index].resourceID
        guard let owner = try? stored(resource.modelID), owner.control?.downloadOwner?.matches(disk.downloads![index]) == true,
              owner.control?.automaticRegistrationRevoked != true else { return }
        if let value = try? stored(resource.modelID), value.record.state == .preparationRequired {
            mutate(resource.modelID) { $0.record.registrationState = .pending }
            // Preserve a failed preparation until the user explicitly retries it.
            do { try persist() } catch { /* retained files; persistence admission stays closed */ }
            return
        }
        do { try registerResource(resource); disk.downloads![index].postActionError = nil }
        catch {
            disk.downloads![index].postActionError = error.localizedDescription
            disk.downloads![index].postActionErrorCode = WorkflowIssue.presentation(for: error)?.code ?? "modelManagement.operationFailed"
            disk.downloads![index].postActionErrorArguments = WorkflowIssue.presentation(for: error)?.arguments
            mutate(disk.downloads![index].resourceID.modelID) { $0.record.registrationState = .pending }
        }
        do { try persist() } catch { /* download remains completed; secondary persistence error gates queue */ }
    }
    /// App-owned engine validation. A view closing cannot cancel a download job.
    public func configureDownloadPreparation(validate: @escaping @Sendable (URL) async throws -> ModelReference) {
        guard indexFailure == nil else { return }
        downloadPreparedValidator = validate
        scheduleDownloads()
    }

    private func validateDownloadPreparation(_ captured: ModelDownloadTask, owner: UUID) throws {
        try Task.checkCancellation()
        let task = disk.downloads![try taskIndex(captured.id)], source = try stored(captured.resourceID.modelID)
        guard localAddition?.id == owner, downloadPreparationID == captured.id,
              task.generation == captured.generation, task.attemptID == captured.attemptID,
              task.recipeIdentity == captured.recipeIdentity, task.hasPreparationConsent,
              task.state == .completed, source.control?.downloadOwner?.matches(task) == true,
              source.recipeIdentity == captured.recipeIdentity, source.deletion == nil,
              source.record.storage == .managed, source.control?.role != .execution,
              source.control?.fileState == .verified, source.control?.automaticRegistrationRevoked != true else {
            throw ModelLibraryError.integrity("Download preparation ownership changed.", presentationCode: "model.failure.preparationOwnerChanged")
        }
        if disk.records.contains(where: { $0.control?.parentResourceID == captured.resourceID &&
            $0.control?.role == .execution && ($0.control?.automaticRegistrationRevoked == true ||
                $0.control?.fileState == .deleted || $0.deletion != nil) }) {
            throw ModelLibraryError.unavailable("Prepared model addition was revoked or changed.", presentationCode: "model.failure.preparedAdditionRevoked")
        }
    }

    private func startDownloadPreparation(_ captured: ModelDownloadTask) throws {
        try requireAdmission(); try requireIdleWorker()
        try requireACERecoveryCleared(for: captured.resourceID.modelID)
        guard captured.state == .completed, captured.hasPreparationConsent,
              let validate = downloadPreparedValidator else {
            throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable")
        }
        let index = try taskIndex(captured.id), previous = disk.downloads
        disk.downloads![index].preparationRunning = true
        do { try persist(purpose: "prepareDownload") }
        catch { disk.downloads = previous; throw error }
        let owner = UUID()
        downloadPreparationID = captured.id
        let job = Task<ModelID, any Error> {
            let result: Result<ModelID, any Error>
            do { result = .success(try await self.performDownloadPreparation(captured, owner: owner, validate: validate)) }
            catch { result = .failure(error) }
            self.finishDownloadPreparation(captured, owner: owner, result: result)
            return try result.get()
        }
        localAddition = (owner, job)
    }

    private func performDownloadPreparation(_ captured: ModelDownloadTask, owner: UUID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelID {
        try validateDownloadPreparation(captured, owner: owner)
        let source = captured.resourceID.modelID
        // Also protects the raw parent while reusing a previously published child.
        let lease = try acquireForBackup(source)
        defer { release(lease) }
        if let child = try preparedAdditionResource(for: source),
           try stored(child.modelID).record.registrationState == .registered {
            // Registration was already committed; only the download receipt
            // was lost or failed. Verify the existing identity, then save it.
            _ = try resolve(child.modelID)
            try validateDownloadPreparation(captured, owner: owner)
            return child.modelID
        }
        let selection = try await inspectLocalFiles(at: lease.reference.directory,
            catalogID: captured.catalogID, validatePrepared: nil)
        try validateDownloadPreparation(captured, owner: owner)
        let checked: @Sendable (URL) async throws -> ModelReference = { url in
            try await self.validateDownloadPreparation(captured, owner: owner)
            let reference = try await validate(url)
            try await self.validateDownloadPreparation(captured, owner: owner)
            return reference
        }
        let child = try await performLocalAddition(selection, storage: .managed, validatePrepared: checked, owner: owner)
        try validateDownloadPreparation(captured, owner: owner)
        let value = try stored(child)
        guard value.control?.parentResourceID == captured.resourceID, value.control?.role == .execution,
              value.record.catalogID == captured.catalogID, value.recipeIdentity == captured.recipeIdentity,
              value.record.registrationState == .registered else {
            throw ModelLibraryError.integrity("Prepared model identity changed after addition.", presentationCode: "model.failure.preparedIdentityChangedAfterAddition")
        }
        return child
    }

    private func retainDownloadPreparationFailure(_ id: UUID, error: any Error) {
        guard let index = try? taskIndex(id) else { return }
        disk.downloads![index].preparationRunning = false
        disk.downloads![index].postActionError = error.localizedDescription
        let issue = WorkflowIssue.presentation(for: error)
        disk.downloads![index].postActionErrorCode = issue?.code ?? (error is CancellationError ? "model.failure.preparationRecoveryPending" : "modelManagement.operationFailed")
        disk.downloads![index].postActionErrorArguments = issue?.arguments
        do { try persist(purpose: "preparationReceipt") }
        catch { /* persistence admission remains closed; completed files are retained */ }
    }

    private func finishDownloadPreparation(_ captured: ModelDownloadTask, owner: UUID, result: Result<ModelID, any Error>) {
        guard localAddition?.id == owner, downloadPreparationID == captured.id else { return }
        if let index = try? taskIndex(captured.id), disk.downloads![index].generation == captured.generation {
            switch result {
            case .success(let child):
                disk.downloads![index].preparationRunning = false
                disk.downloads![index].preparedResourceID = .init(rawValue: child.rawValue)
                disk.downloads![index].postActionError = nil
                do { try persist(purpose: "preparationReceipt") }
                catch { retainDownloadPreparationFailure(captured.id, error: error) }
            case .failure(let error): retainDownloadPreparationFailure(captured.id, error: error)
            }
        }
        downloadPreparationID = nil
        finishLocalAddition(owner)
    }

    public func deleteOwnedCopy(_ resource: ModelResourceID, expected: ModelResource? = nil) async throws {
        try requireAdmission(); try requireIdleWorker(allowingCleanup: resource.modelID)
        let id = resource.modelID
        try requireACERecovery(for: id); try recoverLocalPublication()
        try requireReviewedResource(resource, expected)
        let value = try stored(id)
        guard try acePreparationIntent(for: id) == nil else {
            throw ModelLibraryError.busy("Model preparation is awaiting recovery.", presentationCode: "model.failure.preparationRecoveryPending")
        }
        guard value.record.storage == .managed, !leases.values.contains(where: { $0.modelID == id }),
              !(disk.downloads ?? []).contains(where: { $0.resourceID == resource && !$0.state.isTerminal && $0.state != .paused }),
              !disk.records.contains(where: { $0.control?.parentResourceID == resource && $0.control?.role != .execution && $0.control?.fileState != .deleted }) else {
            throw ModelLibraryError.busy("该副本不受 D 管理，或仍有任务、准备副本及使用引用。", presentationCode: "model.failure.copyDeletionNotOwned")
        }
        guard value.control?.fileState != .deleted else { return }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库磁盘不可用。", presentationCode: "model.failure.libraryDriveUnavailable") }
        try validateManagedRoot(root)
        let installation = "Installations/" + id.description
        let staging = "Staging/" + id.description + "/Content"
        func validateDeletion(_ receipt: DeletionIntent) throws {
            switch receipt.path {
            case installation:
                guard value.verifiedRoot?.sameNode(receipt.root) == true,
                      receipt.files.allSatisfy({ value.verifiedFiles[$0.key] == $0.value }) else {
                    throw ModelLibraryError.unsafePath("Installation changed.", presentationCode: "model.failure.deletionTargetChanged")
                }
            case staging:
                let recipe = try entry(for: id)
                let sizes = Dictionary(uniqueKeysWithValues: recipe.files.map { ($0.path, $0.size) })
                // A stopped transfer can leave up to one unacknowledged
                // range. A completed file must match the recorded version.
                guard receipt.files.allSatisfy({ path, actual in
                    guard let progress = value.files[path], let limit = sizes[path],
                          progress.identity.sameNode(actual), actual.size >= 0 else { return false }
                    if progress.completed == limit { return actual == progress.identity }
                    let length = UInt64(actual.size)
                    return length >= progress.completed && length <= limit &&
                        length - progress.completed <= Self.chunkBytes
                }) else {
                    throw ModelLibraryError.unsafePath("暂存中有未知文件；未删除。", presentationCode: "model.failure.unknownStagingNotDeleted")
                }
            default:
                throw ModelLibraryError.unsafePath("Deletion owner changed.", presentationCode: "model.failure.deletionTargetChanged")
            }
        }
        if value.deletion == nil {
            let published = try Self.exists(installation, in: root)
            let directory = published ? try resolved(value) : try stagingContent(id, create: true)
            let files = try directory.entries(expectedPaths: value.control?.role == .execution || value.control?.preparationRecipe == ModelACEPreparation.recipe ? Set(value.verifiedFiles.keys) : Set(try entry(for: id).files.map(\.path)))
            let receipt = DeletionIntent(path: published ? installation : staging, root: directory.identity, files: files)
            try validateDeletion(receipt)
            mutate(id) {
                $0.deletion = receipt
                $0.control?.fileState = .deleting; $0.record.availability = .unavailable
            }
            do { try persist(purpose: "deleteIntent") }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                mutate(id) { $0 = value }; throw error
            } // no unlink is permitted until the intent is durable
        }
        let intent = try stored(id).deletion!
        try validateDeletion(intent)
        try persist(purpose: "deleteIntent") // retries must also confirm durability before unlink
        // Actor does not yield through the destructive phase; no new lease/worker can enter.
        do {
            if try Self.exists(intent.path, in: root) {
                let directory = try root.child(intent.path)
                guard intent.root.sameNode(directory.identity) else { throw ModelLibraryError.unsafePath("删除目标身份已改变。", presentationCode: "model.failure.deletionTargetChanged") }
                try directory.removeRemainingKnownFiles(intent.files) {
                    try checkpoint("delete.unlink." + $0)
                    try validateManagedRoot(root)
                }
                try validateManagedRoot(root)
                let (parent, name) = try root.parent(intent.path); defer { Darwin.close(parent) }
                guard unlinkat(parent, name, AT_REMOVEDIR) == 0, fsync(parent) == 0 else { throw ModelDirectory.failure("删除空副本目录", presentationCode: "model.fileFailure.deleteEmptyCopy") }
            }
            mutate(id) { $0.control?.fileState = .deleted; $0.deletion = nil; $0.record.availability = .unavailable; $0.record.error = nil }
            event(id, "filesDeleted"); try persist(purpose: "deleteResult")
        } catch {
            mutate(id) { $0.record.error = "副本删除未完成：" + error.localizedDescription; $0.record.errorCode = "model.failure.copyDeletionIncomplete"; $0.record.errorArguments = WorkflowIssue.causeArguments(for: error) }
            try? persist(); throw error
        }
        scheduleDownloads()
    }
}


extension ModelLibrary {
    private func recordPreparedOutput(_ url: URL, parentID: ModelID, managedID: ModelID? = nil) throws -> ModelID {
        let parent = try stored(parentID), scope = try ModelScopedLocation(url), directory = try ModelDirectory(scope.url)
        let files = try directory.entries()
        let tree = try directory.requiredTree(paths: Set(files.keys))
        let id = managedID ?? ModelID()
        var control = ModelResourceControl(fileState: .verified, origin: .prepared)
        control.role = .execution; control.parentResourceID = .init(rawValue: parentID.rawValue)
        control.preparationRecipe = parent.recipeIdentity; control.lastVerified = now(); control.requiredPaths = files.keys.sorted()
        // The preparer owns publication. Inventory conservatively treats the output
        // as external; this command never authorizes arbitrary output deletion.
        let publishedRecord = StoredRecord(record: .init(id: id, catalogID: parent.record.catalogID, revision: parent.record.revision,
            storage: managedID == nil ? .external : .managed, state: .installed, availability: .available,
            downloadedBytes: files.values.reduce(0) { $0 + UInt64(max(0, $1.size)) },
            totalBytes: files.values.reduce(0) { $0 + UInt64(max(0, $1.size)) }, error: nil, directory: scope.url,
            activeLeaseCount: 0, registrationState: .unregistered), bookmark: scope.bookmark,
            recipeIdentity: parent.recipeIdentity, verifiedFiles: tree.files, verifiedDirectories: tree.directories,
            verifiedRoot: directory.identity, publicationRoot: managedID == nil ? nil : directory.identity, control: control)
        externalScopes[id] = scope
        if managedID != nil { try commitLocalPublication(publishedRecord) }
        else { disk.records.append(publishedRecord); event(id, "prepared"); try persist(purpose: "prepared") }
        return id
    }
    /// Only an explicit preparation/add command opts in. Old files-only download
    /// intent is unchanged. Keep the preparation slot until validation and save end.
    public func prepareAndRegisterVideo(_ id: ModelID, in parent: URL,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelResourceID {
        if let child = try preparedAdditionResource(for: id) {
            try await registerPreparedResource(child, validate: validate)
            return child
        }
        let output = try await prepareVideo(id, in: parent, checkpoint: { _ in }, completeAddition: validate)
        guard let child = try preparedAdditionResource(for: id), try stored(child.modelID).record.directory?.standardizedFileURL.path == output.standardizedFileURL.path else {
            throw ModelLibraryError.integrity("Prepared model identity changed after addition.", presentationCode: "model.failure.preparedIdentityChangedAfterAddition")
        }
        return child
    }

    /// A retry reuses a uniquely identified published child, never a latest row.
    public func preparedAdditionResource(for parentID: ModelID) throws -> ModelResourceID? {
        try requireAdmission(); try recoverPreparedPublication()
        return try preparedChild(of: stored(parentID)).map { .init(rawValue: $0.record.id.rawValue) }
    }
    private func preparedChild(of parent: StoredRecord) throws -> StoredRecord? {
        let parentID = parent.record.id
        let children = disk.records.filter { $0.control?.parentResourceID?.modelID == parentID &&
            $0.control?.role == .execution && $0.control?.fileState == .verified && $0.deletion == nil &&
            $0.recipeIdentity == parent.recipeIdentity && $0.record.catalogID == parent.record.catalogID &&
            $0.record.revision == parent.record.revision }
        guard children.count <= 1 else { throw ModelLibraryError.integrity("More than one prepared copy matches this source; select the exact copy in the model library.", presentationCode: "model.failure.preparedCopiesAmbiguous") }
        return children.first
    }

    private func registerDuringPreparation(_ id: ModelID, parentID: ModelID, owner: UUID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws {
        guard preparationJobs[parentID]?.lease.id == owner, leases[owner]?.modelID == parentID else {
            throw ModelLibraryError.integrity("Model preparation owner changed.", presentationCode: "model.failure.preparationOwnerChanged")
        }
        let original = try stored(id), directory = try resolved(original)
        guard original.control?.parentResourceID?.modelID == parentID, original.control?.role == .execution,
              original.control?.automaticRegistrationRevoked != true else {
            throw ModelLibraryError.integrity("Prepared model addition was revoked or changed.", presentationCode: "model.failure.preparedAdditionRevoked")
        }
        let lease = ModelUsageLease(id: UUID(), modelID: id,
            reference: .init(directory: directory.url, revision: original.record.revision))
        leases[lease.id] = lease
        defer { release(lease) }
        do {
            try Task.checkCancellation()
            let reference = try await validate(directory.url)
            try Task.checkCancellation()
            guard preparationJobs[parentID]?.lease.id == owner, leases[owner]?.modelID == parentID,
                  try stored(id).control?.automaticRegistrationRevoked != true else {
                throw ModelLibraryError.integrity("Model preparation owner changed.", presentationCode: "model.failure.preparationOwnerChanged")
            }
            try commitPreparedRegistration(id, reference: reference, original: original)
        } catch { preparedRegistrationFailed(id, error: error); throw error }
    }

    public func registerPreparedResource(_ resource: ModelResourceID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws {
        try await registerPreparedResource(resource, additionOwner: nil, validate: validate)
    }
    private func registerPreparedResource(_ resource: ModelResourceID, additionOwner: UUID?,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws {
        try requireAdmission(); try requireIdleWorker(additionOwner: additionOwner)
        let id = resource.modelID
        try requireACERecovery(for: id)
        try settlePreparedPublication(for: id)
        let original = try stored(id)
        guard original.control?.role == .execution, original.control?.fileState == .verified else {
            throw ModelLibraryError.unavailable("该资源不是已确认的执行包。", presentationCode: "model.failure.preparedResourceUnconfirmed")
        }
        let directory = try resolved(original)
        let lease = ModelUsageLease(id: UUID(), modelID: id, reference: .init(directory: directory.url, revision: original.record.revision))
        leases[lease.id] = lease
        // Keep the heavy-operation slot until adapter validation and persistence finish.
        // Keep a typed D-owned reason across the existing worker's persisted
        // raw diagnostic. The result belongs only to this awaited registration.
        let typedFailure = Mutex<WorkflowIssue?>(nil)
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let reference = try await validate(directory.url)
                try Task.checkCancellation()
                try await self.commitPreparedRegistration(id, reference: reference, original: original)
            } catch {
                if let issue = error as? WorkflowIssue { typedFailure.withLock { $0 = issue } }
                await self.preparedRegistrationFailed(id, error: error)
            }
            await self.release(lease)
            await self.preparedRegistrationEnded(id)
        }
        let worker = workers[id]
        await withTaskCancellationHandler { await worker?.value } onCancel: { worker?.cancel() }
        if let error = try stored(id).record.error {
            // Preserve cancellation only on failure. A committed registration
            // must not turn into a cancellation because its caller stopped late.
            try Task.checkCancellation()
            if let issue = typedFailure.withLock({ $0 }) { throw issue }
            throw ModelLibraryError.unavailable(error)
        }
    }
    private func commitPreparedRegistration(_ id: ModelID, reference: ModelReference, original: StoredRecord) throws {
        let current = try resolved(original)
        guard reference.directory.standardizedFileURL == current.url.standardizedFileURL, reference.revision?.isEmpty == false else {
            throw ModelLibraryError.integrity("执行包验证返回错误的资源身份。", presentationCode: "model.failure.preparedValidationIdentityMismatch")
        }
        mutate(id) { $0.control?.executionRevision = reference.revision; $0.record.registrationState = .registered; $0.record.error = nil; $0.control?.automaticRegistrationRevoked = false }
        event(id, "registered")
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = original }; throw error
        }
    }
    private func preparedRegistrationFailed(_ id: ModelID, error: any Error) {
        mutate(id) { $0.record.retainFailure(error) }; try? persist()
    }
    private func preparedRegistrationEnded(_ id: ModelID) { workers[id] = nil; scheduleDownloads() }
}

extension ModelLibrary {
    /// Explicit full verification, separate from registration and selection.
    public func reverifyResource(_ resource: ModelResourceID,
        preparedValidator: (@Sendable (URL) async throws -> ModelReference)? = nil) async throws {
        try requireAdmission(); try requireIdleWorker()
        let id = resource.modelID
        try requireACERecovery(for: id)
        let original = try stored(id)
        guard !leases.values.contains(where: { $0.modelID == id }), original.deletion == nil,
              (original.control?.fileState != .partial || (original.needsWanTokenizerUpgrade == true && original.record.storage == .external && original.control?.role != .execution)),
              original.control?.fileState != .deleted else {
            throw ModelLibraryError.busy("资源正在使用、未完成或已删除，不能完整校验。", presentationCode: "model.failure.fullVerificationUnavailable")
        }
        if original.record.storage == .foreignLibrary {
            try await reverifyForeignRecord(original)
            return
        }
        // External rebind already verifies and preserves the original registration.
        if original.record.storage == .external {
            guard let url = original.record.directory else { throw ModelLibraryError.unavailable("原位置尚不可用。", presentationCode: "model.failure.originalLocationUnavailable") }
            try await rebind(id, to: url, preparedValidator: preparedValidator)
            return
        }
        guard let root = libraryRoot else { throw ModelLibraryError.unavailable("模型库不可用。", presentationCode: "model.failure.libraryUnavailable") }
        try validateManagedRoot(root)
        let directory = try root.child("Installations/" + id.description)
        let remountTree: ModelRequiredTree?
        if original.verifiedRoot?.sameNode(directory.identity) != true {
            // Explicit revalidation only. Admission and runtime FD checks remain strict;
            // root relocation alone never makes a model runnable.
            guard original.control?.role != .execution,
                  let expected = original.verifiedRoot,
                  expected.device == disk.rootDeviceBeforeRemount,
                  expected.device != directory.identity.device,
                  expected.inode == directory.identity.inode,
                  let volume = disk.rootVolumeUUID,
                  try root.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString == volume else {
                throw ModelLibraryError.unsafePath("原副本身份已改变。", presentationCode: "model.failure.originalCopyChanged")
            }
            let current = try directory.requiredTree(paths: Set(original.verifiedFiles.keys))
            guard !original.verifiedFiles.isEmpty,
                  current.files.allSatisfy({ path, identity in
                      identity.device == directory.identity.device &&
                          original.verifiedFiles[path]?.sameVersionAfterRemount(identity, oldDevice: expected.device) == true
                  }),
                  (original.verifiedDirectories ?? [:]).allSatisfy({ path, identity in
                      identity.device == expected.device && current.directories[path]?.inode == identity.inode &&
                          current.directories[path]?.device == directory.identity.device
                  }) else { throw ModelLibraryError.unsafePath("原副本身份已改变。", presentationCode: "model.failure.originalCopyChanged") }
            remountTree = current
        } else { remountTree = nil }
        let entry = try entry(for: id)
        setState(id, .verifying)
        do { try persist() }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error {
                setState(id, .failed)
                mutate(id) { $0.record.retainFailure(error) }
                try? persist()
            } else { mutate(id) { $0 = original } }
            throw error
        }
        workers[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let job = Task.detached { try original.control?.role == .execution ? directory.verifyRequired(Self.preparedFiles(in: directory, entry: entry)) : Self.verifyExternal(directory, entry: entry) }
                let tree = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                if let remountTree, tree != remountTree {
                    throw ModelLibraryError.unsafePath("原副本身份已改变。", presentationCode: "model.failure.originalCopyChanged")
                }
                await self.verified(id, directory: directory, files: tree.files, directories: tree.directories)
                if original.control?.role == .execution { await self.restoreVerifiedExecutionState(id, original: original) }
                await self.workerEnded(id, error: nil)
            } catch { await self.workerEnded(id, error: error) }
        }
        await workers[id]?.value
        if let error = try stored(id).record.error { throw ModelLibraryError.integrity(error) }
    }
    private func restoreVerifiedExecutionState(_ id: ModelID, original: StoredRecord) {
        mutate(id) { $0.record.state = .installed; $0.record.registrationState = original.record.registrationState }
        try? persist(purpose: "executionReverified")
    }
    // A checkpoint without even a recorded URL cannot use today's preference
    // to break a tie. Count offline sources too, but group generated children
    // with their source (a source and its execution copy are one selection).
    func checkLegacyInstallation(_ id: ModelID, reference: ModelReference, missingLocation: Bool) throws {
        if missingLocation {
            let catalog = try stored(id).record.catalogID
            let owners = Set(disk.records.compactMap { row -> ModelID? in
                guard row.record.catalogID == catalog, row.record.directory != nil else { return nil }
                if row.control?.role == .execution, let parent = row.control?.parentResourceID { return parent.modelID }
                return row.record.id
            })
            guard owners.count <= 1 else {
                throw ModelLibraryError.unavailable("Select the installation again.", presentationCode: "modelManagement.multipleFiles")
            }
        }
        try checkKnownResourceRegistration(reference)
    }
    public func checkKnownResourceRegistration(_ reference: ModelReference) throws {
        if let lease = try acquireKnownResource(reference) { release(lease) }
    }
}


private extension ModelLocalFileSelection {
    func validateOriginal(in directory: ModelDirectory) throws {
        guard directory.identity == rootIdentity,
              try originalTree.map({ try directory.requiredTree(paths: Set($0.files.keys)) == $0 }) ?? true else {
            throw ModelLibraryError.integrity("Selected files changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
    }
}

extension ModelLibrary {
    private func requireOutsideLibraryStorage(_ source: ModelDirectory) throws {
        if source.url.pathComponents.contains(where: { $0.lowercased() == ".d-model-library" }) {
            throw ModelLibraryError.unsafePath("Choose the source library root instead of its private storage.",
                                               presentationCode: "modelManagement.local.chooseLibraryRoot")
        }
    }

    private func requireExternalLocation(_ source: ModelDirectory) throws {
        // Recovery can already have a live external owner inside our own
        // staging tree. Preserve its protection under the current lock only.
        // The chooser, rebind and library destination never get this exception.
        if let root = libraryRoot {
            let staging = root.url.path + "/Staging/"
            let path = source.url.path
            if path.hasPrefix(staging),
               !path.dropFirst(staging.count).split(separator: "/").contains(where: { $0.lowercased() == ".d-model-library" }) {
                try validateManagedRoot(root)
                return
            }
        }
        try requireOutsideLibraryStorage(source)
    }

    private func requireStandaloneSource(_ source: ModelDirectory) throws {
        // An existing managed row can be selected for its own preparation or
        // retry. That exception never grants a destination or external rebind.
        if disk.records.contains(where: { $0.record.storage == .managed &&
            $0.verifiedRoot?.sameNode(source.identity) == true }) { return }
        try requireOutsideLibraryStorage(source)
    }

    private struct ForeignInstallations {
        let root: ModelDirectory
        let installations: ModelDirectory
        let lock: ModelFileHandle
        let owner: UUID
        let markerIdentity: ModelFileIdentity
        let lockIdentity: ModelFileIdentity

        func validateAuthority() throws {
            try root.validateLocation()
            try installations.validateLocation()
            guard try root.fileIdentity("library.lock") == lockIdentity,
                  try root.read("owner.json", maximum: 64) == Data(owner.uuidString.utf8),
                  try root.fileIdentity("owner.json") == markerIdentity else {
                throw ModelLibraryError.integrity("Source library changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
        }
    }

    private func readOnlyInstallations(_ directory: ModelDirectory) throws -> ForeignInstallations {
        try requireOutsideLibraryStorage(directory)
        let root = try directory.child(".d-model-library")
        let lock = ModelFileHandle(try root.openFile("library.lock"))
        guard flock(lock.descriptor, LOCK_SH | LOCK_NB) == 0 else {
            throw ModelLibraryError.busy("Library in use.", presentationCode: "model.failure.libraryUsedByAnotherApp")
        }
        let marker = try root.fileIdentity("owner.json")
        let data = try root.read("owner.json", maximum: 64)
        guard let owner = UUID(uuidString: String(decoding: data, as: UTF8.self)),
              Data(owner.uuidString.utf8) == data, owner != disk.libraryID else {
            throw ModelLibraryError.unsupportedLocalFiles
        }
        let other = ForeignInstallations(root: root, installations: try root.child("Installations"), lock: lock,
            owner: owner, markerIdentity: marker, lockIdentity: try ModelDirectory.identity(lock.descriptor, regular: true))
        try other.validateAuthority()
        return other
    }

    /// Inspect only the published UUID directories of the explicitly selected
    /// library. Derived packs need their own validation and cannot be inferred
    /// from the presence of raw model files.
    private func foreignSelections(_ scope: ModelScopedLocation, directory: ModelDirectory,
                                   entries: [ModelCatalogEntry]) async throws -> [ModelLocalFileSelection] {
        try Task.checkCancellation()
        let other = try readOnlyInstallations(directory)
        defer { withExtendedLifetime((scope, other)) {} }
        let names = try FileManager.default.contentsOfDirectory(atPath: other.installations.url.path)
            .filter { UUID(uuidString: $0) != nil }.sorted()
        var results = [ModelLocalFileSelection]()
        let volumeUUID = try? directory.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let eligible = entries.filter { $0.preparation == .none && !$0.localPreparedOnly &&
            !ModelACEPreparation.supports($0) && Self.localVideoProfile($0) == nil }
        var rejected: (any Error)?
        for name in names {
            try Task.checkCancellation()
            let candidate: ModelDirectory
            do { candidate = try other.installations.child(name) }
            catch {
                // Validate the parent lease before skipping an unusable sibling.
                try Task.checkCancellation()
                try other.validateAuthority()
                rejected = error
                continue
            }
            for entry in eligible {
                try Task.checkCancellation()
                guard let tree = try? candidate.requiredTree(paths: Set(entry.files.map(\.path))),
                      entry.files.allSatisfy({ tree.files[$0.path]?.size == Int64(exactly: $0.size) }) else { continue }
                let job = Task.detached {
                    try Task.checkCancellation()
                    return try candidate.verifyRequiredInstallation(entry)
                }
                do {
                    let checked = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                    try Task.checkCancellation()
                    guard checked == tree else { throw ModelLibraryError.unsupportedLocalFiles }
                    // An independent copy takes only pinned paths. In-place
                    // use exposes the whole directory to the engine.
                    let exact = (try? candidate.entries(expectedPaths: Set(checked.files.keys))) == checked.files
                    let grant = ModelLocalFileSelection.ForeignGrant(bookmark: scope.bookmark,
                        selectedRoot: directory.identity, owner: other.owner, root: other.root.identity,
                        installations: other.installations.identity, installationName: name,
                        marker: other.markerIdentity, lock: other.lockIdentity, volumeUUID: volumeUUID)
                    results.append(.init(directory: candidate.url, catalogID: entry.id, revision: entry.revision,
                        prepared: false, supportsOriginal: exact, estimatedBytes: entry.totalBytes,
                        rootIdentity: candidate.identity,
                        foreignSource: .init(grant: grant, tree: checked)))
                } catch {
                    try Task.checkCancellation()
                    rejected = error
                }
            }
        }
        try Task.checkCancellation()
        try other.validateAuthority()
        if results.isEmpty { throw rejected ?? ModelLibraryError.unsupportedLocalFiles }
        // A complete installation also supports copying. Keep every complete
        // choice, and only offer copy-only sources where none is complete.
        let complete = Set(results.filter(\.supportsOriginal).map(\.catalogID))
        return results.filter { $0.supportsOriginal || !complete.contains($0.catalogID) }
    }

    private func independentCopy(for entry: ModelCatalogEntry) -> StoredRecord? {
        disk.records.first(where: { $0.record.catalogID == entry.id && $0.record.revision == entry.revision
            && $0.record.storage == .managed && $0.record.state == .installed && $0.control?.fileState == .verified
            && $0.record.registrationState == .registered && $0.deletion == nil && (try? resolved($0)) != nil })
    }

    private func openForeignSource(at location: URL, installation: ModelFileIdentity, revision: String,
        foreign: ModelLocalFileSelection.ForeignSource, entry: ModelCatalogEntry) throws -> ForeignRead {
        let grant = foreign.grant
        let scope = try ModelScopedLocation.restore(grant.bookmark, readOnly: true)
        let selected = try ModelDirectory(scope.url)
        if let volume = grant.volumeUUID,
           try selected.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString != volume {
            throw ModelLibraryError.integrity("Library changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        guard selected.identity.sameNode(grant.selectedRoot), UUID(uuidString: grant.installationName) != nil else {
            throw ModelLibraryError.integrity("Library changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        let other = try readOnlyInstallations(selected)
        let source = try other.installations.child(grant.installationName)
        guard source.url == location, source.identity == installation,
              other.root.identity.sameNode(grant.root), other.installations.identity.sameNode(grant.installations),
              other.markerIdentity == grant.marker, other.lockIdentity == grant.lock,
              other.owner == grant.owner, entry.revision == revision, entry.preparation == .none,
              !entry.localPreparedOnly, !ModelACEPreparation.supports(entry), Self.localVideoProfile(entry) == nil,
              try source.requiredTree(paths: Set(entry.files.map(\.path))) == foreign.tree else {
            throw ModelLibraryError.integrity("Selected installation changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try other.validateAuthority()
        return (scope, other, source)
    }

    private func openForeignRecord(_ value: StoredRecord) throws -> ForeignRead {
        try requireACERecoveryCleared(for: value.record.id)
        guard value.record.storage == .foreignLibrary, let grant = value.foreignGrant,
              let location = value.record.directory, let root = value.verifiedRoot,
              let directories = value.verifiedDirectories else { throw ModelLibraryError.unsupportedLocalFiles }
        let tree = ModelRequiredTree(files: value.verifiedFiles, directories: directories)
        let read = try openForeignSource(at: location, installation: root, revision: value.record.revision,
            foreign: .init(grant: grant, tree: tree), entry: entry(for: value.record.id))
        guard try read.source.entries(expectedPaths: Set(tree.files.keys)) == tree.files else {
            throw ModelLibraryError.integrity("Installation changed.", presentationCode: "model.failure.modelClosureMismatch")
        }
        try read.library.validateAuthority()
        return read
    }

    private func reverifyForeignRecord(_ original: StoredRecord) async throws {
        let id = original.record.id, owner = UUID()
        let read = try openForeignRecord(original)
        defer { withExtendedLifetime(read) {} }
        let entry = try entry(for: id)
        let job = Task.detached {
            guard try read.source.verifyInstallation(entry, files: entry.files) == original.verifiedFiles else {
                throw ModelLibraryError.integrity("Installation changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
            try read.library.validateAuthority()
            return id
        }
        localAddition = (owner, job)
        defer { finishLocalAddition(owner) }
        _ = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        try requireAdmission()
        let current = try stored(id)
        _ = try openForeignRecord(current)
        mutate(id) {
            $0.control?.lastVerified = now()
            $0.record.availability = .available
            $0.record.locationIssue = nil
        }
        do { try persist() }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            mutate(id) { $0 = current }
            throw error
        }
    }

    // Only for an explicitly selected, digest-checked installation. Runtime
    // admission still requires openForeignRecord with the current grant.
    private func matchesForeignInstallation(_ existing: StoredRecord, selection: ModelLocalFileSelection,
        foreign: ModelLocalFileSelection.ForeignSource) -> Bool {
        let current = foreign.grant
        guard existing.record.storage == .foreignLibrary,
              existing.record.catalogID == selection.catalogID, existing.record.revision == selection.revision,
              let old = existing.foreignGrant, old.owner == current.owner,
              old.installationName == current.installationName,
              let installation = existing.verifiedRoot, let directories = existing.verifiedDirectories else { return false }

        let oldDevice = old.root.device, newDevice = current.root.device
        if let volume = old.volumeUUID {
            guard volume == current.volumeUUID else { return false }
        } else if oldDevice != newDevice {
            // Older grants embedded the volume in bookmark metadata. Reading
            // that metadata does not resolve the bookmark or open the old URL.
            guard let volume = NSURL.resourceValues(forKeys: [.volumeUUIDStringKey],
                fromBookmarkData: old.bookmark)?[.volumeUUIDStringKey] as? String,
                volume == current.volumeUUID else { return false }
        }
        func sameNode(_ a: ModelFileIdentity, _ b: ModelFileIdentity) -> Bool {
            a.device == oldDevice && b.device == newDevice && a.inode == b.inode
        }
        func sameVersion(_ a: ModelFileIdentity, _ b: ModelFileIdentity) -> Bool {
            sameNode(a, b) && (a == b || a.sameVersionAfterRemount(b, oldDevice: oldDevice))
        }
        guard sameNode(old.selectedRoot, current.selectedRoot), sameNode(old.root, current.root),
              sameNode(old.installations, current.installations),
              sameVersion(old.marker, current.marker), sameVersion(old.lock, current.lock),
              sameVersion(installation, selection.rootIdentity),
              directories.count == foreign.tree.directories.count,
              existing.verifiedFiles.count == foreign.tree.files.count else { return false }
        for (path, node) in directories {
            guard let fresh = foreign.tree.directories[path], sameNode(node, fresh) else { return false }
        }
        for (path, file) in existing.verifiedFiles {
            guard let fresh = foreign.tree.files[path], sameVersion(file, fresh) else { return false }
        }
        return true
    }

    private func registerForeignReference(_ selection: ModelLocalFileSelection,
        foreign: ModelLocalFileSelection.ForeignSource, entry: ModelCatalogEntry,
        source: ModelDirectory, library: ForeignInstallations) throws -> ModelID {
        guard selection.supportsOriginal,
              try source.entries(expectedPaths: Set(foreign.tree.files.keys)) == foreign.tree.files else {
            throw WorkflowIssue("Copy required.", code: "modelManagement.local.foreignIncomplete")
        }
        try library.validateAuthority()
        try Task.checkCancellation()
        let previous = disk.records
        let id: ModelID
        if let existing = previous.first(where: { matchesForeignInstallation($0, selection: selection, foreign: foreign) }) {
            id = existing.record.id
            try requireACERecoveryCleared(for: id)
            guard !leases.values.contains(where: { $0.modelID == id }) else {
                throw ModelLibraryError.busy("Model in use.", presentationCode: "model.failure.modelRelocationBusy")
            }
            mutate(id) {
                if let old = existing.record.directory, old != source.url {
                    $0.retiredLocations = (existing.retiredLocations ?? []) + [.init(url: old, root: existing.verifiedRoot)]
                }
                $0.foreignGrant = foreign.grant
                $0.record.registrationState = .registered
                $0.control?.automaticRegistrationRevoked = false
            }
        } else {
            id = ModelID()
            disk.records.append(StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
                storage: .foreignLibrary, state: .installed, availability: .available, downloadedBytes: entry.totalBytes,
                totalBytes: entry.totalBytes, error: nil, directory: source.url, activeLeaseCount: 0),
                foreignGrant: foreign.grant, recipeIdentity: try Self.recipeIdentity(entry),
                control: .init(fileState: .verified, origin: .foreignLibrary)))
        }
        verified(id, directory: source, files: foreign.tree.files, directories: foreign.tree.directories)
        do { try persist(purpose: "registration") }
        catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
            disk.records = previous
            throw error
        }
        return id
    }

    private func reuseForeignInstallation(_ selection: ModelLocalFileSelection,
        foreign: ModelLocalFileSelection.ForeignSource, storage: ModelStorageKind) async throws -> ModelID {
        let entry = try catalogEntry(selection.catalogID)
        let (scope, other, source) = try openForeignSource(at: selection.directory, installation: selection.rootIdentity,
            revision: selection.revision, foreign: foreign, entry: entry)
        defer { withExtendedLifetime((scope, other)) {} }
        if storage != .managed {
            return try registerForeignReference(selection, foreign: foreign, entry: entry, source: source, library: other)
        }
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        try validateManagedRoot(root)
        if let existing = independentCopy(for: entry) {
            _ = try resolved(existing)
            return existing.record.id
        }
        return try await publishIndependentCopy(original: nil, source: source, root: root, entry: entry,
            copyFiles: entry.files, expected: foreign.tree, checkpoint: { _ in }, afterIndexRename: {}, foreignLibrary: other)
    }

    /// A user-selected folder only. Layout/size narrows the fixed recipes; the
    /// accepted addition still verifies every pinned digest before registration.
    public func inspectLocalCandidates(at url: URL, catalogID: String? = nil, revision: String? = nil,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> [ModelLocalFileSelection] {
        try requireAdmission()
        try Task.checkCancellation()
        let id = UUID()
        let job = Task {
            try await performLocalInspection(at: url, catalogID: catalogID, revision: revision, validatePrepared: validatePrepared)
        }
        localInspections[id] = job
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        let registered = localInspections.removeValue(forKey: id)
        try Task.checkCancellation()
        guard accepting, registered != nil else { throw CancellationError() }
        return try result.get()
    }

    private func performLocalInspection(at url: URL, catalogID: String?, revision: String?,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> [ModelLocalFileSelection] {
        try Task.checkCancellation()
        if let catalogID { try requireOffered(catalogID) }
        let scope = try ModelScopedLocation(url, readOnly: true), directory = try ModelDirectory(scope.url)
        defer { withExtendedLifetime(scope) {} }
        try requireStandaloneSource(directory)
        let entries = catalog.filter { WorkbenchModelAvailability.offers(catalogID: $0.id) && (catalogID == nil || $0.id == catalogID) && (revision == nil || $0.revision == revision) }
        if try Self.exists(".d-model-library", in: directory) {
            return try await foreignSelections(scope, directory: directory, entries: entries)
        }
        let prepared = try Self.exists("D-VIDEO-PACK.json", in: directory) || Self.exists("D-VIDEO-PREPARED.json", in: directory)
        let reference: ModelReference?
        if prepared {
            guard let validatePrepared else { throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            reference = try await validatePrepared(directory.url)
        } else { reference = nil }
        var matches = [ModelLocalFileSelection]()
        for entry in entries {
            try Task.checkCancellation()
            if let reference {
                guard entry.workflowIdentity == "video:" + (reference.revision ?? ""),
                      reference.directory.standardizedFileURL == directory.url.standardizedFileURL else { continue }
                let files = try Self.preparedFiles(in: directory, entry: entry)
                let tree = try directory.requiredTree(paths: Set(files.map(\.path)))
                guard files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) else { continue }
                matches.append(.init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: true,
                    supportsOriginal: true, estimatedBytes: files.reduce(0) { $0 + $1.size }, rootIdentity: directory.identity,
                    originalTree: tree))
            } else if Self.localVideoProfile(entry) != nil {
                if let selection = try? Self.inspectRawVideo(directory, entry: entry) { matches.append(selection) }
            } else if !entry.localPreparedOnly,
                      let tree = try? directory.requiredTree(paths: Set(entry.files.map(\.path))),
                      entry.files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) {
                matches.append(.init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: false,
                    supportsOriginal: entry.preparation == .none, estimatedBytes: entry.totalBytes, rootIdentity: directory.identity,
                    preparationBytes: try ModelACEPreparation.supports(entry) ? ModelACEPreparation.estimatedDerivedBytes(in: directory) : nil,
                    originalTree: tree))
            }
        }
        if matches.isEmpty, !prepared, catalogID == nil, revision == nil {
            matches = try await discoverChildren(of: directory, bookmark: scope.bookmark, entries: entries)
        }
        if matches.isEmpty, !prepared {
            // Offer a repair hint only. Never register, select or bypass a digest on a near match.
            var hints = [(entry: ModelCatalogEntry, file: String)]()
            var pathError: ModelLibraryError?
            for entry in entries where !entry.localPreparedOnly && Self.localVideoProfile(entry) == nil && entry.files.count >= 2 {
                var missing: String?
                var consistent = true
                for item in entry.files {
                    try Task.checkCancellation()
                    do {
                        if try directory.fileIdentity(item.path).size != Int64(item.size) {
                            consistent = false
                            break
                        }
                    } catch ModelLibraryError.fileAccess(_, ENOENT, _, _) {
                        if missing != nil { consistent = false; break }
                        missing = item.path
                    } catch let error as ModelLibraryError {
                        pathError = pathError ?? error
                        consistent = false
                        break
                    }
                }
                if consistent, let missing { hints.append((entry, missing)) }
            }
            if let error = pathError { throw error }
            if hints.count == 1, let hint = hints.first {
                throw ModelLibraryError.unavailable("Missing \(hint.file) for \(hint.entry.id)",
                    presentationCode: "modelManagement.local.missingComponent",
                    arguments: ["model": hint.entry.title, "file": hint.file])
            }
        }
        guard !matches.isEmpty else { throw ModelLibraryError.unsupportedLocalFiles }
        return matches
    }

    // Never invoke the recursive inspection/registration path here. Probe only
    // fixed filenames, sizes and identities. Markers are validated on explicit add.
    private func discoverChildren(of root: ModelDirectory, bookmark: Data,
                                  entries: [ModelCatalogEntry]) async throws -> [ModelLocalFileSelection] {
        var choices = [ModelLocalFileSelection]()
        var parents = [""]
        for depth in 1...2 {
            var next = [String]()
            for prefix in parents {
                try Task.checkCancellation()
                guard let parent = prefix.isEmpty ? root : try? root.child(String(prefix.dropLast())),
                      parent.identity.device == root.identity.device else { continue }
                let names: [String]
                do { names = try parent.discoveryChildren() }
                catch { try Task.checkCancellation(); if depth == 1 { throw error }; continue }
                for name in names {
                    try Task.checkCancellation()
                    await Task.yield()
                    let path = prefix + name
                    guard let child = try? parent.child(name), child.identity.device == root.identity.device,
                          (try? Self.exists(".d-model-library", in: child)) == false,
                          let pack = try? Self.exists("D-VIDEO-PACK.json", in: child),
                          let converted = try? Self.exists("D-VIDEO-PREPARED.json", in: child),
                          !converted else { continue }
                    for entry in entries where !entry.files.isEmpty {
                        try Task.checkCancellation()
                        var paths = entry.files.map { ($0.path, $0.size) }
                        var split = false
                        if pack {
                            if ModelVideoPreparation.profile(for: entry) != nil {
                                paths = paths.map { ("model/" + $0.0, $0.1) }
                            } else if !entry.localPreparedOnly { continue }
                            guard let marker = try? child.fileIdentity("D-VIDEO-PACK.json"),
                                  (1...65536).contains(marker.size) else { continue }
                            paths.append(("D-VIDEO-PACK.json", UInt64(marker.size)))
                        } else if entry.localPreparedOnly {
                            guard Self.localVideoProfile(entry) != nil,
                                  let raw = try? Self.inspectRawVideo(child, entry: entry) else { continue }
                            split = raw.splitVideoSource
                            if split { paths = Self.videoSourceFiles(entry, prefix: "model/").map { ($0.path, $0.size) } }
                        }
                        guard let first = paths.first,
                              (try? child.fileIdentity(first.0).size) == Int64(exactly: first.1),
                              let tree = try? child.requiredTree(paths: Set(paths.map { $0.0 })),
                              paths.allSatisfy({ tree.files[$0.0]?.size == Int64(exactly: $0.1) }) else { continue }
                        let added = disk.records.contains { stored in
                            guard stored.record.catalogID == entry.id, stored.record.revision == entry.revision,
                                  stored.deletion == nil, stored.verifiedRoot?.sameNode(child.identity) == true,
                                  stored.verifiedFiles == tree.files else { return false }
                            if stored.record.registrationState == .registered { return true }
                            return disk.records.contains {
                                $0.control?.parentResourceID?.modelID == stored.record.id &&
                                $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                                $0.record.registrationState == .registered && $0.deletion == nil
                            }
                        }
                        choices.append(.init(directory: child.url, catalogID: entry.id, revision: entry.revision,
                            prepared: pack, supportsOriginal: pack || entry.preparation == .none,
                            estimatedBytes: paths.reduce(UInt64(0)) { $0 + $1.1 }, rootIdentity: child.identity,
                            splitVideoSource: split, originalTree: tree,
                            discovery: .init(bookmark: bookmark, parent: root.identity, relativePath: path, added: added)))
                    }
                    if depth == 1, !pack { next.append(path + "/") }
                }
            }
            parents = next
        }
        try Task.checkCancellation()
        try root.validateLocation()
        return choices
    }

    private func openSelection(_ selection: ModelLocalFileSelection) throws -> (ModelScopedLocation, ModelDirectory) {
        guard let scan = selection.discovery else {
            let scope = try ModelScopedLocation(selection.directory, readOnly: true)
            return (scope, try ModelDirectory(scope.url))
        }
        let scope = try ModelScopedLocation.restore(scan.bookmark, readOnly: true)
        let parent = try ModelDirectory(scope.url)
        guard parent.identity.sameNode(scan.parent),
              let child = try? parent.child(scan.relativePath),
              child.url.standardizedFileURL == selection.directory.standardizedFileURL else {
            throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try selection.validateOriginal(in: child)
        return (scope, child)
    }

    /// Explicit chooser inspection only; never called from a view's body or idle refresh.
    public func inspectLocalFiles(at url: URL, catalogID: String,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> ModelLocalFileSelection {
        try requireOffered(catalogID)
        let entry = try catalogEntry(catalogID), scope = try ModelScopedLocation(url, readOnly: true)
        let directory = try ModelDirectory(scope.url)
        try requireStandaloneSource(directory)
        let isPrepared = try Self.exists("D-VIDEO-PACK.json", in: directory) || Self.exists("D-VIDEO-PREPARED.json", in: directory)
        if isPrepared {
            guard entry.preparation != .none, let validatePrepared else { throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            let reference = try await validatePrepared(directory.url)
            guard reference.directory.standardizedFileURL == directory.url.standardizedFileURL,
                  entry.workflowIdentity == "video:" + (reference.revision ?? "") else {
                throw ModelLibraryError.integrity("Prepared files do not match this exact model and precision.", presentationCode: "model.failure.preparedExactModelMismatch")
            }
            return .init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: true, supportsOriginal: true,
                         estimatedBytes: nil, rootIdentity: directory.identity)
        }
        if Self.localVideoProfile(entry) != nil { return try Self.inspectRawVideo(directory, entry: entry) }
        guard !entry.localPreparedOnly else { throw ModelLibraryError.unsupportedLocalFiles }
        // Validate the selected layout before offering a file-use promise; full
        // content verification remains part of the accepted operation.
        let tree = try directory.requiredTree(paths: Set(entry.files.map(\.path)))
        return .init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: false,
                     supportsOriginal: entry.preparation == .none, estimatedBytes: entry.totalBytes, rootIdentity: directory.identity,
                     preparationBytes: try ModelACEPreparation.supports(entry) ? ModelACEPreparation.estimatedDerivedBytes(in: directory) : nil,
                     originalTree: tree)
    }

    public func registerLocalFiles(_ selection: ModelLocalFileSelection, storage: ModelStorageKind,
        expectedRoot: UUID? = nil, validatePrepared: (@Sendable (URL) async throws -> ModelReference)?) async throws -> ModelID {
        try requireAdmission(); try requireIdleWorker(); try Task.checkCancellation()
        if storage == .managed {
            guard let root = libraryRoot, expectedRoot == nil || expectedRoot == connectionID else {
                throw ModelLibraryError.busy("Library location changed.", presentationCode: "model.failure.downloadSelectionChanged")
            }
            try validateManagedRoot(root)
        }
        let id = UUID()
        let job = Task { try await performLocalAddition(selection, storage: storage, validatePrepared: validatePrepared, owner: id) }
        localAddition = (id, job)
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        finishLocalAddition(id)
        return try result.get()
    }
    private func finishLocalAddition(_ id: UUID) {
        guard localAddition?.id == id else { return }
        localAddition = nil; scheduleDownloads()
    }
    private func performLocalAddition(_ selection: ModelLocalFileSelection, storage: ModelStorageKind,
        validatePrepared: (@Sendable (URL) async throws -> ModelReference)?, owner: UUID) async throws -> ModelID {
        try requireAdmission(); try Task.checkCancellation()
        try requireOffered(selection.catalogID)
        try recoverLocalPublication()
        if let foreign = selection.foreignSource {
            return try await reuseForeignInstallation(selection, foreign: foreign, storage: storage)
        }
        guard storage != .foreignLibrary else { throw ModelLibraryError.unsupportedLocalFiles }
        let (scope, directory) = try openSelection(selection)
        defer { withExtendedLifetime(scope) {} }
        try requireStandaloneSource(directory)
        try selection.validateOriginal(in: directory)
        let entry = try catalogEntry(selection.catalogID)
        guard entry.revision == selection.revision else { throw ModelLibraryError.integrity("Selected model revision changed.", presentationCode: "model.failure.selectedRevisionChanged") }
        try checkACESelection(directory, reusingCopyFor: storage == .managed ? entry.id : nil)
        if storage == .managed, ModelACEPreparation.supports(entry) {
            if let source = disk.records.first(where: {
                $0.record.storage == .external && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                    $0.verifiedRoot?.sameNode(directory.identity) == true
            }), let copy = managedCopy(of: source), copy.control?.preparationRecipe == ModelACEPreparation.recipe {
                _ = try resolved(source)
                try acceptPreparedACEPackage(copy, entry: entry)
                return copy.record.id
            }
            try requireACELibraryRecoveryCleared()
        }
        guard storage == .managed || selection.supportsOriginal else { throw WorkflowIssue("This format requires a model copy.", code: "modelManagement.local.originalUnsupported") }
        if selection.prepared {
            guard let validatePrepared else { throw ModelLibraryError.unavailable("Prepared model validation is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            return try await registerPreparedLocal(at: directory.url, entry: entry, storage: storage, additionOwner: owner, validate: validatePrepared)
        }
        if Self.localVideoProfile(entry) != nil {
            guard storage == .managed, let validatePrepared else { throw WorkflowIssue("This format requires a model copy.", code: "modelManagement.local.originalUnsupported") }
            return try await addRawVideo(selection, entry: entry, source: directory, owner: owner, validate: validatePrepared)
        }
        if storage == .managed, let space = try localFileSpace(selection), space.additionalBytes > 0 {
            try requireLocalSpace(space.additionalBytes)
            additionBytes = space.additionalBytes
        }
        defer { additionBytes = 0 }
        let prior = Dictionary(uniqueKeysWithValues: disk.records.map { ($0.record.id, $0.record.registrationState) })
        let source: ModelID
        if storage == .managed, entry.preparation == .required,
           let owned = disk.records.first(where: { $0.record.storage == .managed && $0.record.catalogID == entry.id &&
               $0.record.revision == entry.revision && $0.record.state == .preparationRequired &&
               $0.control?.role != .execution && $0.control?.fileState == .verified && $0.deletion == nil &&
               $0.verifiedRoot?.sameNode(directory.identity) == true }) {
            // Reuse this exact downloaded raw installation. Preparation creates
            // only the execution child, without re-registering/copying the raw bytes.
            _ = try resolved(owned); source = owned.record.id
        } else {
            source = try await registerExternal(at: directory.url, catalogID: entry.id, additionOwner: owner, selection: selection)
        }
        if storage == .external {
            // Only an explicit new original-file selection removes a previous
            // execution-copy binding. A missing copy never silently rebinds.
            if try stored(source).control?.executionCopyID != nil {
                try setExecutionCopy(nil, for: source)
            }
            return source
        }
        // Source inventory is provenance. A new copy request does not also
        // authorize the source as a second execution installation.
        if prior[source] != .registered, try stored(source).record.registrationState == .registered { try unregister(source) }
        if entry.preparation == .none {
            let result = try await copyExistingToLibrary(source, checkpoint: { _ in }, additionOwner: owner)
            if ModelACEPreparation.supports(entry) {
                mutate(result) { $0.control?.weightPreparationConsent = ModelACEPreparation.recipe }
                try persist()
                try await attachACEFiles(result, additionOwner: owner)
            }
            try registerResource(.init(rawValue: result.rawValue))
            return result
        }
        guard let validatePrepared, let root = libraryRoot else { throw ModelLibraryError.unavailable("Choose a model library and a supported preparation engine.", presentationCode: "model.failure.libraryAndPreparerRequired") }
        try validateManagedRoot(root)
        // Retry an already published exact prepared child, including registration
        // failure, without rerunning conversion or copying the raw source first.
        if let prior = disk.records.first(where: { $0.control?.parentResourceID?.modelID == source &&
            $0.control?.role == .execution && $0.control?.fileState == .verified && $0.record.storage == .managed }) {
            try await registerPreparedResource(.init(rawValue: prior.record.id.rawValue), additionOwner: owner, validate: validatePrepared)
            return prior.record.id
        }
        let id = ModelID(), parent = try root.child("Installations")
        // Keep the preparation slot and parent/child leases through adapter
        // validation and registration persistence before dispatching queued work.
        _ = try await prepareVideo(source, in: parent.url, checkpoint: { _ in },
            managedOutput: id, completeAddition: validatePrepared, additionOwner: owner)
        return id
    }

    private func registerPreparedLocal(at url: URL, entry: ModelCatalogEntry, storage: ModelStorageKind, additionOwner: UUID,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelID {
        let scope = try ModelScopedLocation(url, readOnly: true), source = try ModelDirectory(scope.url)
        if let owner = disk.records.first(where: { $0.record.storage == .managed && $0.verifiedRoot?.sameNode(source.identity) == true }) {
            guard owner.record.catalogID == entry.id, storage == .managed else { throw ModelLibraryError.busy("This folder already belongs to a managed installation; use its existing record.", presentationCode: "model.failure.managedFolderExistingRecord") }
            try await registerPreparedResource(.init(rawValue: owner.record.id.rawValue), additionOwner: additionOwner, validate: validate)
            return owner.record.id
        }
        let existing = disk.records.first { $0.record.catalogID == entry.id && $0.control?.role == .execution &&
            $0.record.storage == .external && $0.verifiedRoot?.sameNode(source.identity) == true }
        let sourceID: ModelID
        if let existing { sourceID = existing.record.id }
        else {
            let id = ModelID()
            let job = Task.detached { try source.verifyRequired(Self.preparedFiles(in: source, entry: entry)) }
            // Hold the same serialized heavy-operation slot through full verification,
            // adapter validation and record publication. Shutdown drains this task.
            workers[id] = Task { [weak self] in
                guard let self else { return }
                do {
                    let tree = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                    let reference = try await validate(source.url)
                    try Task.checkCancellation()
                    guard entry.workflowIdentity == "video:" + (reference.revision ?? ""),
                          reference.directory.standardizedFileURL == source.url.standardizedFileURL,
                          try source.requiredTree(paths: Set(tree.files.keys)) == tree else {
                        throw WorkflowIssue("Prepared model identity changed; files retained.", code: "modelManagement.local.filesChanged")
                    }
                    try await self.recordExternalPrepared(id, entry: entry, source: source, scope: scope, tree: tree, reference: reference)
                } catch { await self.setLocalRegistrationFailure(id, error: error) }
            }
            let worker = workers[id]
            await withTaskCancellationHandler { await worker?.value } onCancel: { worker?.cancel() }
            workers[id] = nil
            defer { localRegistrationFailures[id] = nil; scheduleDownloads() }
            if let error = localRegistrationFailures[id] { throw error }
            try Task.checkCancellation()
            sourceID = id
        }
        if storage == .external {
            try await registerPreparedResource(.init(rawValue: sourceID.rawValue), additionOwner: additionOwner, validate: validate)
            return sourceID
        }
        let result = try await copyExistingToLibrary(sourceID, checkpoint: { _ in }, additionOwner: additionOwner)
        try await registerPreparedResource(.init(rawValue: result.rawValue), additionOwner: additionOwner, validate: validate)
        return result
    }
    static func preparedPackBytes(for entry: ModelCatalogEntry) -> UInt64? {
        guard let profile = localVideoProfile(entry),
              let marker = try? JSONEncoder().encode(ExternalVideoModelManifest(profile: profile)) else { return nil }
        let (size, overflow) = entry.totalBytes.addingReportingOverflow(UInt64(marker.count))
        return overflow ? nil : size
    }
    private static func localVideoProfile(_ entry: ModelCatalogEntry) -> ExternalVideoExecutionProfile? {
        guard entry.localPreparedOnly else { return nil }
        return [ExternalVideoExecutionProfile.ltx23BF16Full, .ltx23Q8GemmaQ4].first {
            entry.workflowIdentity == "video:" + $0.modelIdentity && entry.revision == $0.modelRevision
        }
    }
    private static func videoSourceFiles(_ entry: ModelCatalogEntry, prefix: String) -> [ModelFile] {
        entry.files.filter { $0.path.hasPrefix(prefix) }.map {
            ModelFile(path: String($0.path.dropFirst(prefix.count)), size: $0.size,
                      sha256: $0.sha256, digestAlgorithm: $0.digestAlgorithm)
        }
    }
    private static func inspectRawVideo(_ directory: ModelDirectory, entry: ModelCatalogEntry) throws -> ModelLocalFileSelection {
        func matches(_ files: [ModelFile]) -> Bool {
            guard !files.isEmpty, let tree = try? directory.requiredTree(paths: Set(files.map(\.path))) else { return false }
            return files.allSatisfy { tree.files[$0.path]?.size == Int64($0.size) }
        }
        let combined = matches(entry.files)
        guard combined || matches(videoSourceFiles(entry, prefix: "model/")) else { throw ModelLibraryError.unsupportedLocalFiles }
        return .init(directory: directory.url, catalogID: entry.id, revision: entry.revision, prepared: false,
            supportsOriginal: false, estimatedBytes: entry.totalBytes, rootIdentity: directory.identity, splitVideoSource: !combined)
    }
    /// The companion is selected explicitly; no sibling-directory or whole-disk search.
    public func selectLocalTextEncoder(_ selection: ModelLocalFileSelection, at url: URL) throws -> ModelLocalFileSelection {
        guard selection.splitVideoSource, !selection.prepared else { throw ModelLibraryError.unsupportedLocalFiles }
        let entry = try catalogEntry(selection.catalogID)
        guard Self.localVideoProfile(entry) != nil, entry.revision == selection.revision else { throw ModelLibraryError.unsupportedLocalFiles }
        let scope = try ModelScopedLocation(url), directory = try ModelDirectory(scope.url)
        try requireOutsideLibraryStorage(directory)
        let files = Self.videoSourceFiles(entry, prefix: "text_encoder/")
        let tree = try directory.requiredTree(paths: Set(files.map(\.path)))
        guard !files.isEmpty, files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) else { throw ModelLibraryError.unsupportedLocalFiles }
        var result = selection; result.textEncoderDirectory = directory.url; result.textEncoderRootIdentity = directory.identity
        return result
    }
    private func noteCopyDirectory(_ path: String, identity: ModelFileIdentity) {
        copyKnownDirectories[path] = identity
    }
    private func addRawVideo(_ selection: ModelLocalFileSelection, entry: ModelCatalogEntry, source: ModelDirectory,
        owner: UUID, validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelID {
        guard let profile = Self.localVideoProfile(entry), let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        let exactValidator: @Sendable (URL) async throws -> ModelReference = { url in
            let reference = try await validate(url)
            guard reference.revision == profile.modelIdentity, reference.directory.standardizedFileURL == url.standardizedFileURL else {
                throw WorkflowIssue("Prepared model identity changed; files retained.", code: "modelManagement.local.filesChanged")
            }
            return reference
        }
        let companionScope = try selection.textEncoderDirectory.map(ModelScopedLocation.init)
        let companion = try companionScope.map { try ModelDirectory($0.url) }
        guard !selection.needsTextEncoder,
              !selection.splitVideoSource || companion?.identity == selection.textEncoderRootIdentity else {
            throw ModelLibraryError.unsupportedLocalFiles
        }
        try validateManagedRoot(root)
        let sourceRoots = [source.identity] + (companion.map { [$0.identity] } ?? [])
        let modelFiles = selection.splitVideoSource ? Self.videoSourceFiles(entry, prefix: "model/") : entry.files
        let encoderFiles = selection.splitVideoSource ? Self.videoSourceFiles(entry, prefix: "text_encoder/") : []
        let verification = Task.detached { () throws -> (ModelRequiredTree, ModelRequiredTree?) in
            let first = try source.verifyRequired(modelFiles)
            let second = try companion.map { try $0.verifyRequired(encoderFiles) }
            return (first, second)
        }
        let (modelTree, encoderTree) = try await withTaskCancellationHandler { try await verification.value } onCancel: { verification.cancel() }
        try Task.checkCancellation()
        // A completed copy or post-publication save retry uses the already durable
        // exact installation. It never recopies weights or re-enables a removed one.
        if let prior = disk.records.first(where: { $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
            $0.record.storage == .managed && $0.localSourceRoots?.count == sourceRoots.count &&
            zip($0.localSourceRoots ?? [], sourceRoots).allSatisfy({ $0.sameNode($1) }) &&
            $0.control?.role == .execution && $0.control?.fileState == .verified && $0.control?.automaticRegistrationRevoked != true }) {
            try await registerPreparedResource(.init(rawValue: prior.record.id.rawValue), additionOwner: owner, validate: exactValidator)
            return prior.record.id
        }
        guard let space = try localFileSpace(selection) else { throw ModelLibraryError.unsupportedLocalFiles }
        try requireLocalSpace(space.additionalBytes)
        let id = ModelID(), staging = try root.child("Staging")
        let stage = try staging.child(id.description, create: true)
        let marker = Data((disk.libraryID.uuidString + "\n" + id.description + "\n" + entry.revision).utf8)
        try stage.atomicWrite(marker, to: "owner", replace: false)
        let content = try stage.child("Content", create: true)
        copyKnownFiles = [:]; copyKnownDirectories = [:]
        var journaled = false
        currentCopy = .init(sourceID: id, copiedBytes: 0, totalBytes: space.additionalBytes)
        defer { copyJob = nil; currentCopy = nil; copyKnownFiles = [:]; copyKnownDirectories = [:]; withExtendedLifetime(companionScope) {} }
        do {
        let descriptor = try JSONEncoder().encode(ExternalVideoModelManifest(profile: profile))
        let markerFile = ModelFile(path: ExternalVideoModelManifest.filename, size: UInt64(descriptor.count),
            sha256: SHA256.hash(data: descriptor).map { String(format: "%02x", $0) }.joined())
        let required = entry.files + [markerFile]
        // The existing serialized local-addition task owns this bounded copy.
        // Failure retains only this owned stage; originals are read-only.
        let copyCheckpoint = checkpoint
        let job = Task.detached { [self] in
            if selection.splitVideoSource {
                let modelTarget = try content.child("model", create: true)
                await self.noteCopyDirectory("model", identity: modelTarget.identity)
                try await modelTarget.copyRequired(modelFiles, from: source, expected: modelTree) { path, bytes, identity in
                    await self.noteCopy(path: "model/" + path, bytes: bytes, identity: identity, sourceID: id, total: space.additionalBytes)
                    try copyCheckpoint("localVideo.copy")
                }
                guard let companion, let encoderTree else { throw ModelLibraryError.unsupportedLocalFiles }
                let encoderTarget = try content.child("text_encoder", create: true)
                await self.noteCopyDirectory("text_encoder", identity: encoderTarget.identity)
                try copyCheckpoint("localVideo.encoderCreated")
                let offset = modelFiles.reduce(UInt64(0)) { $0 + $1.size }
                try await encoderTarget.copyRequired(encoderFiles, from: companion, expected: encoderTree) { path, bytes, identity in
                    await self.noteCopy(path: "text_encoder/" + path, bytes: bytes + offset, identity: identity, sourceID: id, total: space.additionalBytes)
                    try copyCheckpoint("localVideo.copy")
                }
            } else {
                try await content.copyRequired(entry.files, from: source, expected: modelTree) { path, bytes, identity in
                    await self.noteCopy(path: path, bytes: bytes, identity: identity, sourceID: id, total: space.additionalBytes)
                    try copyCheckpoint("localVideo.copy")
                }
            }
            try content.atomicWrite(descriptor, to: ExternalVideoModelManifest.filename, replace: false)
            await self.noteCopy(path: ExternalVideoModelManifest.filename, bytes: space.additionalBytes, identity: try content.fileIdentity(ExternalVideoModelManifest.filename), sourceID: id, total: space.additionalBytes)
            let verified = try content.verify(required)
            guard try source.requiredTree(paths: Set(modelFiles.map(\.path))) == modelTree,
                  try companion.map({ try $0.requiredTree(paths: Set(encoderFiles.map(\.path))) }) == encoderTree else {
                throw WorkflowIssue("Selected model files changed during preparation.", code: "modelManagement.local.filesChanged")
            }
            return verified
        }
        copyJob = job
        let verified = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        copyJob = nil // Completed bytes no longer occupy the copy worker; localAddition still owns the transaction.
        try Task.checkCancellation()
        guard try content.entries(expectedPaths: Set(required.map(\.path))) == verified else {
            throw WorkflowIssue("Prepared model identity changed; files retained.", code: "modelManagement.local.filesChanged")
        }
        try source.validateLocation(); try companion?.validateLocation(); try validateManagedRoot(root)
        let installations = try root.child("Installations")
        var control = ModelResourceControl(fileState: .verified, origin: .local)
        control.role = .execution; control.executionRevision = profile.modelIdentity; control.lastVerified = now()
        control.requiredPaths = required.map(\.path).sorted()
        let record = StoredRecord(record: .init(id: id, catalogID: entry.id, revision: entry.revision, storage: .managed,
            state: .installed, availability: .available, downloadedBytes: entry.totalBytes + markerFile.size,
            totalBytes: entry.totalBytes + markerFile.size, error: nil, directory: installations.url.appendingPathComponent(id.description),
            activeLeaseCount: 0, registrationState: .unregistered), recipeIdentity: try Self.recipeIdentity(entry),
            verifiedFiles: verified, verifiedRoot: content.identity, localSourceRoots: sourceRoots, publicationRoot: content.identity, control: control)
        try stageLocalPublication(record, stagePath: "Staging/" + id.description + "/Content", afterRename: { try copyCheckpoint("localVideo.journalPublished") })
        journaled = true
        guard renameatx_np(stage.descriptor, "Content", installations.descriptor, id.description, UInt32(RENAME_EXCL)) == 0,
              fsync(stage.descriptor) == 0, fsync(installations.descriptor) == 0 else { throw ModelDirectory.failure("Publish prepared model", presentationCode: "model.fileFailure.publishPreparedModel") }
        try commitLocalPublication(record)
        try? cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: nil)
        try await registerPreparedResource(.init(rawValue: id.rawValue), additionOwner: owner, validate: exactValidator)
        return id
        } catch {
            if !journaled && (try? Self.exists("local-publication.json", in: stateDirectory)) == false {
                // Only files observed as this copy's own writes may be removed.
                // Changed/unknown entries cause cleanup to refuse, never guessed deletion.
                do { try cleanupCopyStage(stage: stage, staging: staging, marker: marker, content: content, knownDirectories: copyKnownDirectories) }
                catch { throw WorkflowIssue("Preparation stopped; changed staging files retained at \(stage.url.path): \(error.localizedDescription)", code: "modelManagement.local.stagingRetained") }
            }
            throw error
        }
    }
    private static func preparedFiles(in directory: ModelDirectory, entry: ModelCatalogEntry) throws -> [ModelFile] {
        if entry.localPreparedOnly {
            let data = try directory.read(ExternalVideoModelManifest.filename, maximum: 65_536)
            let manifest = try JSONDecoder().decode(ExternalVideoModelManifest.self, from: data)
            try manifest.validate()
            guard entry.workflowIdentity == "video:" + manifest.profile.modelIdentity, entry.revision == manifest.modelRevision else {
                throw ModelLibraryError.integrity("Prepared pack differs from the exact local recipe.", presentationCode: "model.failure.preparedLocalRecipeMismatch")
            }
            return entry.files + [.init(path: ExternalVideoModelManifest.filename, size: UInt64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())]
        }
        if ModelWanPreparation.supports(entry) { return try ModelWanPreparation.requiredFiles(in: directory, entry: entry) }
        return try ModelVideoPreparation.requiredFiles(in: directory, entry: entry)
    }
    private func recordExternalPrepared(_ id: ModelID, entry: ModelCatalogEntry, source: ModelDirectory,
        scope: ModelScopedLocation, tree: ModelRequiredTree, reference: ModelReference) throws {
        var control = ModelResourceControl(fileState: .verified, origin: .local)
        control.role = .execution; control.executionRevision = reference.revision
        control.lastVerified = now(); control.requiredPaths = tree.files.keys.sorted()
        let size = tree.files.values.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
        disk.records.append(.init(record: .init(id: id, catalogID: entry.id, revision: entry.revision,
            storage: .external, state: .installed, availability: .available, downloadedBytes: size, totalBytes: size,
            error: nil, directory: source.url, activeLeaseCount: 0, registrationState: .unregistered), bookmark: scope.bookmark,
            recipeIdentity: try Self.recipeIdentity(entry), verifiedFiles: tree.files, verifiedDirectories: tree.directories,
            verifiedRoot: source.identity, control: control))
        externalScopes[id] = scope
        try persist(purpose: "localPreparedSource")
    }
    private func setLocalRegistrationFailure(_ id: ModelID, error: any Error) { localRegistrationFailures[id] = error }

}


extension ModelLibrary {
    /// Capacity one, serialized with local copy/preparation. The intent precedes
    /// publication, carries exact root/leaves, and is retired only after durable index.
    private func stageLocalPublication(_ record: StoredRecord, stagePath: String, afterRename: (@Sendable () throws -> Void)? = nil) throws {
        try recoverLocalPublication()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try stateDirectory.atomicWrite(encoder.encode(LocalPublication(record: record, stagePath: stagePath)), to: "local-publication.json", replace: false, afterRename: afterRename)
    }
    private func recoverLocalPublication() throws {
        guard try Self.exists("local-publication.json", in: stateDirectory), let root = libraryRoot else { return }
        let pending = try JSONDecoder().decode(LocalPublication.self, from: stateDirectory.read("local-publication.json", maximum: 32 * 1024 * 1024))
        let record = pending.record, final = "Installations/" + record.record.id.description
        try validateManagedRoot(root)
        if !(try Self.exists(final, in: root)) {
            guard let stagePath = pending.stagePath else { throw ModelLibraryError.storage("Published model location is missing; recovery retained.", presentationCode: "model.failure.publishedRecoveryLocationMissing") }
            let stage = try root.child(stagePath)
            guard record.publicationRoot?.sameNode(stage.identity) == true,
                  try stage.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else { throw ModelLibraryError.integrity("Model recovery files changed; all files retained.", presentationCode: "model.failure.modelRecoveryFilesChanged") }
            let (parent, leaf) = try root.parent(stagePath); defer { Darwin.close(parent) }
            let destination = try root.child("Installations")
            guard renameatx_np(parent, leaf, destination.descriptor, record.record.id.description, UInt32(RENAME_EXCL)) == 0,
                  fsync(parent) == 0, fsync(destination.descriptor) == 0 else { throw ModelDirectory.failure("Recover model publication", presentationCode: "model.fileFailure.recoverModelPublication") }
        }
        let directory = try root.child(final)
        guard record.publicationRoot?.sameNode(directory.identity) == true,
              try directory.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else { throw ModelLibraryError.integrity("Published recovery identity changed; files retained.", presentationCode: "model.failure.publishedRecoveryIdentityChanged") }
        if !disk.records.contains(where: { $0.record.id == record.record.id }) { disk.records.append(record) }
        try persist(purpose: "localRecovery")
        try clearLocalPublication()
    }
    private func settlePreparedPublication(for id: ModelID) throws {
        let name = "prepared-publication.json"
        guard try Self.exists(name, in: stateDirectory) else { return }
        let pending = try JSONDecoder().decode(PreparedPublication.self,
            from: stateDirectory.read(name, maximum: 32 * 1024 * 1024))
        // Unrelated resources remain usable even if this output's volume is absent.
        if pending.record.record.id == id { try recoverPreparedPublication() }
    }

    private func recoverPreparedPublication() throws {
        let journal = "prepared-publication.json"
        guard try Self.exists(journal, in: stateDirectory) else { return }
        let pending = try JSONDecoder().decode(PreparedPublication.self,
            from: stateDirectory.read(journal, maximum: 32 * 1024 * 1024))
        var record = pending.record
        guard record.record.storage == .external, record.control?.role == .execution,
              let sourceID = record.control?.parentResourceID?.modelID,
              !pending.stageLeaf.contains("/"), pending.stageLeaf.hasPrefix(".d-"),
              !pending.finalLeaf.contains("/"), pending.finalLeaf != ".", pending.finalLeaf != ".." else {
            throw ModelLibraryError.integrity("Invalid prepared publication recovery record.", presentationCode: "model.failure.preparedRecoveryInvalid")
        }
        let source = try stored(sourceID)
        guard source.record.catalogID == record.record.catalogID, source.record.revision == record.record.revision,
              source.recipeIdentity == record.recipeIdentity else { throw ModelLibraryError.integrity("Prepared source identity changed; files retained.", presentationCode: "model.failure.preparedSourceChanged") }
        let scope = try ModelScopedLocation.restore(pending.parentBookmark), parent = try ModelDirectory(scope.url)
        guard pending.parentIdentity.sameNode(parent.identity),
              record.record.directory?.standardizedFileURL.path == parent.url.appendingPathComponent(pending.finalLeaf).standardizedFileURL.path else {
            throw ModelLibraryError.integrity("Prepared destination identity changed; files retained.", presentationCode: "model.failure.preparedDestinationChanged")
        }
        if !(try Self.exists(pending.finalLeaf, in: parent)) {
            let stage = try parent.child(pending.stageLeaf)
            guard record.publicationRoot?.sameNode(stage.identity) == true,
                  try stage.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else {
                throw ModelLibraryError.integrity("Prepared recovery files changed; all files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
            }
            guard renameatx_np(parent.descriptor, pending.stageLeaf, parent.descriptor, pending.finalLeaf, UInt32(RENAME_EXCL)) == 0,
                  fsync(parent.descriptor) == 0 else { throw ModelDirectory.failure("Recover prepared model publication", presentationCode: "model.fileFailure.recoverPreparedPublication") }
        }
        let directory = try parent.child(pending.finalLeaf)
        guard record.publicationRoot?.sameNode(directory.identity) == true,
              try directory.entries(expectedPaths: Set(record.verifiedFiles.keys)) == record.verifiedFiles else {
            throw ModelLibraryError.integrity("Published prepared model changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
        }
        let outputScope = try ModelScopedLocation(directory.url)
        record.bookmark = outputScope.bookmark
        if let index = disk.records.firstIndex(where: { $0.record.id == record.record.id }) {
            let existing = disk.records[index]
            guard existing.verifiedRoot?.sameNode(directory.identity) == true,
                  existing.verifiedFiles == record.verifiedFiles else { throw ModelLibraryError.integrity("Prepared inventory owner changed.", presentationCode: "model.failure.preparedInventoryOwnerChanged") }
            // Startup may have projected the journal before access was restored.
            // Persist the renewed scope without overwriting registration/revocation.
            disk.records[index].bookmark = outputScope.bookmark
        } else { disk.records.append(record) }
        externalScopes[record.record.id] = outputScope
        try persist(purpose: "prepared")
        try clearPublicationJournal(journal)
        preparedRecoveryIssue = nil
    }

    private func clearLocalPublication() throws { try clearPublicationJournal("local-publication.json") }
    private func clearPublicationJournal(_ name: String, expected: ModelFileIdentity? = nil,
                                         syncAfterUnlink: ((Int32) throws -> Void)? = nil) throws {
        let identity = try expected ?? stateDirectory.fileIdentity(name)
        // The state directory also owns the index. Remove this exact journal,
        // not a whole-directory model-file set.
        let (parent, name) = try stateDirectory.parent(name)
        defer { Darwin.close(parent) }
        guard try stateDirectory.fileIdentity(name) == identity,
              unlinkat(parent, name, 0) == 0 else {
            throw ModelLibraryError.storage("Could not retire model publication recovery record.", presentationCode: "model.failure.publicationRecoveryRetirementFailed")
        }
        if let syncAfterUnlink {
            try syncAfterUnlink(parent)
        } else if fsync(parent) != 0 {
            throw ModelDirectory.failure("Sync model publication recovery removal", presentationCode: "model.failure.publicationRecoveryRetirementFailed")
        }
    }
    private func commitLocalPublication(_ record: StoredRecord, afterRename: @escaping @Sendable () throws -> Void = {}) throws {
        // A preparer has already persisted its exact pre-publication intent.
        guard try Self.exists("local-publication.json", in: stateDirectory) else { throw ModelLibraryError.storage("Model publication recovery record is missing; files retained.", presentationCode: "model.failure.publicationRecoveryMissing") }
        let pending = try JSONDecoder().decode(LocalPublication.self, from: stateDirectory.read("local-publication.json", maximum: 32 * 1024 * 1024))
        guard pending.record.record.id == record.record.id else { throw ModelLibraryError.integrity("Model publication owner changed.", presentationCode: "model.failure.publicationOwnerChanged") }
        if !disk.records.contains(where: { $0.record.id == record.record.id }) { disk.records.append(record) }
        try persist(afterRename: afterRename)
        try clearLocalPublication()
    }
}

private extension ModelLibrary {
    enum ACEJournal: String, CaseIterable, Codable {
        case preparation = "ace-preparation"
        case attachment = "ace-attachment"
        case cleanup = "ace-cleanup"

        var legacyName: String { rawValue + ".json" }
        func name(for id: ModelID) -> String { rawValue + "." + id.description + ".json" }
        func scopedID(_ name: String) -> ModelID? {
            let prefix = rawValue + "."
            guard name.hasPrefix(prefix), name.hasSuffix(".json"),
                  let uuid = UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(5))) else { return nil }
            let id = ModelID(rawValue: uuid)
            return name == self.name(for: id) ? id : nil
        }
    }
    struct ACERecoveryFailure: Equatable {
        let journal: ACEJournal
        let owner: ModelID?
        let issue: WorkflowIssue
        let committed: Bool
        let fileIdentity: ModelFileIdentity?
        var incompleteSetAside = false
    }
    enum ACERecoveryMode: Equatable { case recover, identify, reclassify }
    static let aceRecoveryLogger = Logger(subsystem: "D", category: "ModelLibraryRecovery")

    func recoverACEJournalsAtStartup() {
        refreshPendingACESetAside()
        let names: [(journal: ACEJournal, name: String)]
        do {
            names = try aceJournalNames()
        } catch {
            retainACERecoveryFailure(error, journal: .preparation, name: "inventory", owner: nil, recordedID: nil)
            return
        }
        for (journal, name) in names where name != pendingACESetAsideName {
            recoverACEJournal(journal, name: name, mode: .identify)
        }
        for (journal, name) in names where pendingACESetAsideName != Self.unreadableSetAside &&
            journal != .preparation && aceJournalOwners[name] != nil && aceRecoveryFailures[name] == nil {
            recoverACEJournal(journal, name: name)
        }
    }

    func readACEJournal<T: Decodable>(_ type: T.Type, name: String) throws -> (T, ModelFileIdentity) {
        let identity = try stateDirectory.fileIdentity(name)
        let bytes = try stateDirectory.read(name, maximum: 4 * 1024 * 1024)
        guard try stateDirectory.fileIdentity(name) == identity else {
            throw ModelLibraryError.integrity("Preparation record changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        return (try JSONDecoder().decode(type, from: bytes), identity)
    }

    @discardableResult func recoverACEJournal(_ journal: ACEJournal, name: String, mode: ACERecoveryMode = .recover,
                                              expectedOwner: ModelID? = nil) -> Result<Void, any Error> {
        if pendingACESetAsideName == name || (pendingACESetAsideName == Self.unreadableSetAside && mode != .identify) {
            return .failure(aceRecoveryBlock(aceLibraryRecoveryIssue ?? .init("Set Aside recovery is pending."), libraryWide: true))
        }
        var recordedID: ModelID?
        var observedIdentity: ModelFileIdentity?
        var claim: (id: ModelID, identity: ModelFileIdentity)?
        var provenOwner: ModelID?
        var committed = false
        do {
            if let removed = removedACEJournalsAwaitingSync[name] {
                if mode == .reclassify { return .success(()) }
                guard !(try Self.exists(name, in: stateDirectory)) else {
                    observedIdentity = try? stateDirectory.fileIdentity(name)
                    throw ModelLibraryError.integrity("A different journal occupies the retired name.", presentationCode: "model.failure.publicationOwnerChanged")
                }
                if let previous = aceRecoveryFailures[name], let owner = previous.owner {
                    claim = (owner, removed)
                    provenOwner = owner
                    recordedID = owner
                    committed = previous.committed
                }
                try syncACEJournalRemoval(stateDirectory.descriptor)
                removedACEJournalsAwaitingSync[name] = nil
            }
            if try Self.exists(name, in: stateDirectory) {
                observedIdentity = try stateDirectory.fileIdentity(name)
                func identify(_ id: ModelID, identity: ModelFileIdentity) throws -> StoredRecord {
                    recordedID = id
                    let owner = try stored(id)
                    guard identity == observedIdentity, (expectedOwner == nil || expectedOwner == id),
                          name == journal.legacyName || journal.scopedID(name) == id else {
                        throw ModelLibraryError.integrity("Preparation record owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
                    }
                    claim = (id, identity)
                    aceJournalOwners[name] = id
                    if mode != .identify, journal != .preparation {
                        try validateACERecoveryOrder(for: id, journal: journal, name: name)
                    }
                    provenOwner = id
                    return owner
                }
                switch journal {
                case .attachment:
                    let (record, identity) = try readACEJournal(ACEAttachment.self, name: name)
                    let owner = try identify(record.record.record.id, identity: identity)
                    if mode == .recover { try recoverACEAttachment(record, owner: owner, name: name, identity: identity, committed: &committed) }
                case .cleanup:
                    let (record, identity) = try readACEJournal(ACECleanup.self, name: name)
                    let owner = try identify(record.id, identity: identity)
                    if mode == .recover { try recoverACECleanup(record, owner: owner, name: name, identity: identity, committed: &committed) }
                case .preparation:
                    let (record, identity) = try readACEJournal(ACEPreparationIntent.self, name: name)
                    _ = try identify(record.id, identity: identity)
                    try validateACEPreparationLeaf(record.leaf)
                }
            } else { aceJournalOwners[name] = nil }
            if mode == .reclassify, journal != .preparation, let owner = provenOwner {
                // Defer recovery of the survivor to its own operation or startup.
                // Set Aside never performs publication or cleanup on an installation.
                let issue = aceRecoveryFailures[name]?.issue ?? WorkflowIssue("ACE recovery pending.",
                    code: "model.failure.preparationRecoveryPending")
                aceRecoveryFailures[name] = .init(journal: journal, owner: owner, issue: issue, committed: false,
                                                   fileIdentity: nil)
                stateDidChange(urgent: true)
                return .success(())
            }
            if aceRecoveryFailures.removeValue(forKey: name) != nil { stateDidChange(urgent: true) }
            return .success(())
        } catch {
            // The requested owner is a retry constraint, never proof. Keep a
            // matching claim for conflict detection, but isolate only after the
            // current name, payload, identity and recovery order all agree.
            let currentClaim: ModelID? = claim.flatMap { value in
                if (try? stateDirectory.fileIdentity(name)) == value.identity { return value.id }
                if removedACEJournalsAwaitingSync[name] == value.identity,
                   (try? Self.exists(name, in: stateDirectory)) == false { return value.id }
                return nil
            }
            aceJournalOwners[name] = currentClaim
            let owner = currentClaim == provenOwner ? provenOwner : nil
            retainACERecoveryFailure(error, journal: journal, name: name, owner: owner, recordedID: recordedID,
                                     committed: owner != nil && committed, observedIdentity: observedIdentity)
            return .failure(error)
        }
    }

    func validateACERecoveryOrder(for id: ModelID, journal: ACEJournal, name: String) throws {
        for kind in ACEJournal.allCases {
            // An attachment consumes its preparation intent as part of its own
            // ownership checks. Cleanup cannot overlap an unfinished intent.
            if kind == .preparation, journal == .attachment { continue }
            for other in [kind.legacyName, kind.name(for: id)] where other != name {
                guard try Self.exists(other, in: stateDirectory) else { continue }
                let owner: ModelID
                switch kind {
                case .attachment: owner = try readACEJournal(ACEAttachment.self, name: other).0.record.record.id
                case .cleanup: owner = try readACEJournal(ACECleanup.self, name: other).0.id
                case .preparation: owner = try readACEJournal(ACEPreparationIntent.self, name: other).0.id
                }
                guard owner != id, kind.scopedID(other) == nil else {
                    throw ModelLibraryError.integrity("Conflicting preparation records; files retained.", presentationCode: "model.failure.publicationOwnerChanged")
                }
            }
        }
    }

    func retainACERecoveryFailure(_ error: any Error, journal: ACEJournal, name: String, owner: ModelID?, recordedID: ModelID?,
                                  committed: Bool = false, observedIdentity: ModelFileIdentity? = nil) {
        let issue = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription,
            code: error is DecodingError ? "model.failure.preparedRecoveryInvalid" : "modelManagement.operationFailed",
            arguments: ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
        Self.aceRecoveryLogger.error("ACE recovery branch=\(journal.rawValue, privacy: .public) committed=\(committed, privacy: .public) presentationCode=\(issue.code ?? "unknown", privacy: .public) modelID=\(recordedID?.description ?? "unknown", privacy: .public)")
        let failure = ACERecoveryFailure(journal: journal, owner: owner, issue: issue, committed: committed,
                                         fileIdentity: owner == nil ? observedIdentity : nil)
        if aceRecoveryFailures.updateValue(failure, forKey: name) != failure { stateDidChange(urgent: true) }
    }

    var aceLibraryRecoveryIssue: WorkflowIssue? {
        aceLibraryRecoveryName.flatMap { aceRecoveryFailures[$0]?.issue }
    }
    var aceLibraryRecoveryName: String? {
        if let pendingACESetAsideName { return pendingACESetAsideName }
        let libraryFailures = aceRecoveryFailures.keys.sorted().filter { aceRecoveryFailures[$0]?.owner == nil }
        return libraryFailures.first { aceRecoveryRecord($0)?.canSetAside == true } ?? libraryFailures.first
    }
    func aceRecoveryRecord(_ name: String) -> ModelACERecoveryRecord? {
        guard let failure = aceRecoveryFailures[name], failure.owner == nil else { return nil }
        return .init(name: name, stateDirectory: stateDirectory.url,
                     identity: failure.incompleteSetAside ? nil : failure.fileIdentity, managedRoot: libraryRoot?.identity)
    }
    func aceModelRecoveryIssue(_ id: ModelID) -> WorkflowIssue? {
        aceRecoveryFailures.keys.sorted().compactMap { aceRecoveryFailures[$0] }.first { $0.owner == id && !$0.committed }?.issue
    }
    var aceFinalizationIssues: [ModelID: WorkflowIssue] {
        var issues: [ModelID: WorkflowIssue] = [:]
        for name in aceRecoveryFailures.keys.sorted() {
            if let pending = aceRecoveryFailures[name], pending.committed, let owner = pending.owner {
                issues[owner] = issues[owner] ?? pending.issue
            }
        }
        return issues
    }
    func requireACERecovery(for id: ModelID, allowingFinalization: Bool = false) throws {
        let pending = aceRecoveryFailures.filter { $0.value.owner == id }
        for name in pending.keys.sorted() {
            if let failure = pending[name] { recoverACEJournal(failure.journal, name: name, expectedOwner: id) }
        }
        try requireACERecoveryCleared(for: id)
        if !allowingFinalization { try requireACEFinalizationCleared(for: id) }
    }
    func requireACERecoveryCleared(for id: ModelID) throws {
        if let issue = aceModelRecoveryIssue(id) { throw aceRecoveryBlock(issue, libraryWide: false) }
    }
    func requireACEFinalizationCleared(for id: ModelID) throws {
        if let issue = aceFinalizationIssues[id] {
            throw ModelLibraryError.busy(issue.reason, presentationCode: "model.failure.preparationRecoveryPending",
                arguments: WorkflowIssue.causeArguments(for: issue))
        }
    }
    func checkACESelection(_ directory: ModelDirectory, reusingCopyFor catalogID: String? = nil, allowingFinalization: Bool = false) throws {
        guard !aceRecoveryFailures.isEmpty else { return }
        let selected = disk.records.filter { $0.record.directory?.standardizedFileURL.path == directory.url.path ||
            $0.verifiedRoot?.sameNode(directory.identity) == true }
        for value in selected { try requireACERecovery(for: value.record.id, allowingFinalization: allowingFinalization) }
        if let catalogID, let copy = disk.records.first(where: { candidate in
            candidate.record.catalogID == catalogID && candidate.record.storage == .managed &&
                candidate.control?.fileState != .deleted && candidate.deletion == nil && selected.contains {
                    $0.record.catalogID == catalogID && $0.control?.role == candidate.control?.role &&
                        $0.record.id == candidate.control?.parentResourceID?.modelID
                }
        }) { try requireACERecovery(for: copy.record.id) }
    }
    func requireACELibraryRecoveryCleared() throws {
        if let issue = aceLibraryRecoveryIssue { throw aceRecoveryBlock(issue, libraryWide: true) }
    }
    func finishACERecovery(_ journal: ACEJournal, name: String, id: ModelID) throws {
        if case .failure(let error) = recoverACEJournal(journal, name: name, expectedOwner: id) {
            try requireACERecoveryCleared(for: id)
            try requireACELibraryRecoveryCleared()
            throw error
        }
    }
    func aceRecoveryBlock(_ cause: WorkflowIssue, libraryWide: Bool) -> ModelLibraryError {
        .unavailable(cause.reason,
            presentationCode: libraryWide ? "model.library.recoveryPending" : "model.failure.recoveryPendingForModel",
            arguments: WorkflowIssue.causeArguments(for: cause))
    }

    // Keep legacy journal names where possible. An attributable failure can pin
    // its slot while another installation uses its own journal with the same payload.
    func aceJournalName(_ journal: ACEJournal, for id: ModelID) -> String {
        let scoped = journal.name(for: id), legacy = journal.legacyName
        if aceJournalOwners[scoped] != nil || aceRecoveryFailures[scoped] != nil { return scoped }
        if let failure = aceRecoveryFailures[legacy], failure.owner != id { return scoped }
        if let owner = aceJournalOwners[legacy], owner != id { return scoped }
        return legacy
    }
    func syncACEJournalRemoval(_ descriptor: Int32) throws {
        try checkpoint("aceJournal.beforeRetirementSync")
        guard fsync(descriptor) == 0 else {
            throw ModelDirectory.failure("Sync ACE recovery retirement", presentationCode: "model.failure.publicationRecoveryRetirementFailed")
        }
    }
    func retireACEJournal(_ name: String, identity: ModelFileIdentity) throws {
        if name == pendingACESetAsideName || pendingACESetAsideName == Self.unreadableSetAside {
            try requireACELibraryRecoveryCleared()
        }
        try clearPublicationJournal(name, expected: identity) { parent in
            self.removedACEJournalsAwaitingSync[name] = identity
            try self.syncACEJournalRemoval(parent)
            self.removedACEJournalsAwaitingSync[name] = nil
        }
        aceJournalOwners[name] = nil
        if aceRecoveryFailures.removeValue(forKey: name) != nil { stateDidChange(urgent: true) }
    }
    func validateACEJournal(_ name: String, identity: ModelFileIdentity) throws {
        guard try stateDirectory.fileIdentity(name) == identity else {
            throw ModelLibraryError.integrity("Preparation record changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
    }

    struct ACESetAsideStageClaim {
        let path: String
        let root: ModelFileIdentity
        let files: [String: ModelFileIdentity]?
        let markerLeaf: String?
    }

    func aceSetAsideStageClaim(_ journal: ACEJournal, bytes: Data) throws -> ACESetAsideStageClaim {
        let decoder = JSONDecoder()
        switch journal {
        case .preparation:
            struct Stage: Decodable {
                let leaf: String
                let containerRoot: ModelFileIdentity
            }
            let stage = try decoder.decode(Stage.self, from: bytes)
            return .init(path: "Staging/" + stage.leaf, root: stage.containerRoot, files: nil, markerLeaf: stage.leaf)
        case .attachment:
            struct Stage: Decodable {
                let stage: String
                let stageRoot: ModelFileIdentity
                let derived: [String: ModelFileIdentity]
            }
            let stage = try decoder.decode(Stage.self, from: bytes)
            return .init(path: stage.stage, root: stage.stageRoot, files: stage.derived,
                         markerLeaf: stage.stage.split(separator: "/").dropFirst().first.map(String.init))
        case .cleanup:
            struct Stage: Decodable { let id: ModelID; let derivedRoot: ModelFileIdentity; let derivedFiles: [String: ModelFileIdentity] }
            let stage = try decoder.decode(Stage.self, from: bytes)
            return .init(path: "Staging/ace-retired-" + stage.id.description, root: stage.derivedRoot,
                         files: stage.derivedFiles, markerLeaf: nil)
        }
    }

    func aceJournalNames() throws -> [(journal: ACEJournal, name: String)] {
        try stateDirectory.validateLocation()
        let names = try FileManager.default.contentsOfDirectory(atPath: stateDirectory.url.path).sorted()
        try stateDirectory.validateLocation()
        return ACEJournal.allCases.flatMap { journal in
            names.filter { $0 == journal.legacyName || journal.scopedID($0) != nil }.map { (journal, $0) }
        }
    }

    static func pathsOverlap(_ first: String, _ second: String) -> Bool {
        let a = first.precomposedStringWithCanonicalMapping.lowercased()
        let b = second.precomposedStringWithCanonicalMapping.lowercased()
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/") || a == "/" || b == "/"
    }

    func isACEStagingPath(_ path: String, journal: ACEJournal) -> Bool {
        guard let parts = try? ModelDirectory.parts(path), parts.count >= 2, parts[0] == "Staging" else { return false }
        let leaf = parts[1]
        switch journal {
        case .preparation: return parts.count == 2 && (try? validateACEPreparationLeaf(leaf)) != nil
        case .attachment: return parts.count == 3 && parts[2] == "Content" && (try? validateACEPreparationLeaf(leaf)) != nil
        case .cleanup:
            let prefix = "ace-retired-"
            return parts.count == 2 && leaf.hasPrefix(prefix) && UUID(uuidString: String(leaf.dropFirst(prefix.count))) != nil
        }
    }

    func aceDirectoryAncestors(_ directory: ModelDirectory) throws -> [ModelFileIdentity] {
        try directory.validateLocation()
        var current = Darwin.dup(directory.descriptor)
        guard current >= 0 else { throw ModelDirectory.failure("Open staging ownership reference") }
        defer { Darwin.close(current) }
        var identities = [directory.identity]
        for _ in directory.url.pathComponents {
            let parent = Darwin.openat(current, "..", O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard parent >= 0 else { throw ModelDirectory.failure("Verify staging ownership ancestors") }
            Darwin.close(current)
            current = parent
            let identity = try ModelDirectory.identity(current, regular: false)
            if identities.last?.sameNode(identity) == true {
                try directory.validateLocation()
                return identities
            }
            identities.append(identity)
        }
        throw ModelLibraryError.integrity("The staging ownership ancestors could not be verified.")
    }

    func aceStagingConflict(_ path: String, journal: ACEJournal, name: String, stage: ModelDirectory,
                            locations: [URL]) throws -> String? {
        func overlapsLocation(_ owner: URL) -> Bool {
            locations.contains { Self.pathsOverlap(owner.path, $0.path) }
        }
        let modelConflict = "overlaps a registered or retired model directory"
        let liveConflict = "overlaps a model directory held by an active lease"
        let unverified = "could not verify that the staging directory is separate from a model directory"
        let protected = disk.records.flatMap { stored in
            [stored.record.directory, externalScopes[stored.record.id]?.url].compactMap { $0 } +
                (stored.retiredLocations ?? []).map(\.url)
        }
        if protected.contains(where: overlapsLocation) { return modelConflict }
        if leases.values.contains(where: { overlapsLocation($0.reference.directory) }) { return liveConflict }
        if overlapsLocation(stateDirectory.url) { return "overlaps the model library state directory" }
        for publication in ["local-publication.json", "prepared-publication.json"] {
            if try Self.exists(publication, in: stateDirectory) { return "another model publication may use this directory" }
        }
        do {
            let ancestors = try aceDirectoryAncestors(stage)
            var stageNodes = [stage.identity]
            if journal == .preparation, try Self.exists("Content", in: stage) {
                stageNodes.append(try stage.child("Content").identity)
            }
            func overlapsIdentity(_ identity: ModelFileIdentity) -> Bool {
                ancestors.contains { $0.sameNode(identity) } || stageNodes.contains { $0.sameNode(identity) }
            }
            func overlapsDirectory(_ directory: ModelDirectory) throws -> Bool {
                if overlapsIdentity(directory.identity) || overlapsLocation(directory.url) { return true }
                return try aceDirectoryAncestors(directory).contains { ancestor in
                    stageNodes.contains { $0.sameNode(ancestor) }
                }
            }
            if try overlapsDirectory(stateDirectory) { return "overlaps the model library state directory" }
            for other in try aceJournalNames() where other.name != name {
                guard let claim = try? aceSetAsideStageClaim(other.journal,
                    bytes: stateDirectory.read(other.name, maximum: 4 * 1024 * 1024)) else {
                    return "could not verify staging ownership of competing record \(other.name)"
                }
                if Self.pathsOverlap(claim.path, path) || overlapsIdentity(claim.root) {
                    return "competing record \(other.name) also refers to this stage"
                }
            }
            for stored in disk.records {
                if stored.verifiedRoot.map(overlapsIdentity) == true ||
                    stored.verifiedDirectories?.values.contains(where: overlapsIdentity) == true { return modelConflict }
                for retired in stored.retiredLocations ?? [] {
                    if retired.root.map(overlapsIdentity) == true { return modelConflict }
                    do {
                        if try overlapsDirectory(ModelDirectory(retired.url)) { return modelConflict }
                    } catch ModelLibraryError.fileAccess(_, let code, _, _) where code == ENOENT && retired.root != nil {
                        // The retired node has already been compared against
                        // each opened directory in the bounded staging tree.
                    }
                }
                // Managed installation roots are under Installations, outside
                // the bounded Stage tree. External bookmarks can resolve after a move.
                guard stored.record.storage == .external else { continue }
                let known = externalScopes[stored.record.id]?.url ?? stored.record.directory
                var directory = known.flatMap { try? ModelDirectory($0) }
                var restoredScope: ModelScopedLocation?
                if directory == nil || stored.verifiedRoot.map({ directory?.identity.sameNode($0) != true }) == true {
                    restoredScope = stored.bookmark.flatMap { try? ModelScopedLocation.restore($0, readOnly: true) }
                    directory = restoredScope.flatMap { try? ModelDirectory($0.url) }
                }
                defer { withExtendedLifetime(restoredScope) {} }
                guard let directory, stored.verifiedRoot.map({ directory.identity.sameNode($0) }) != false else {
                    return unverified
                }
                if try overlapsDirectory(directory) { return modelConflict }
            }
            for lease in leases.values {
                if let directory = try? ModelDirectory(lease.reference.directory) {
                    if try overlapsDirectory(directory) { return liveConflict }
                } else if !disk.records.contains(where: { $0.record.id == lease.modelID && $0.verifiedRoot != nil }) {
                    return unverified
                }
            }
        } catch {
            return unverified
        }
        return nil
    }

    func aceSetAsideStage(_ journal: ACEJournal, name: String, bytes: Data,
                          root: ModelDirectory) throws -> (ModelACESetAsideConfirmation.Stage?, String?) {
        guard let claim = try? aceSetAsideStageClaim(journal, bytes: bytes) else {
            let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
            let path = object?["stage"] as? String ?? (object?["leaf"] as? String).map { "Staging/" + $0 }
            return (nil, path.map { "\($0) (ownership could not be verified)" })
        }
        let path = claim.path
        guard isACEStagingPath(path, journal: journal) else { return (nil, "\(path) (outside the owned ACE staging layout)") }
        let url = root.url.appendingPathComponent(path, isDirectory: true)
        do {
            let stage = try root.child(path)
            let parent = try ModelDirectory(stage.url.deletingLastPathComponent())
            guard stage.identity.sameNode(claim.root) else {
                return (nil, "\(url.path) (directory identity changed)")
            }
            let files: [String: ModelFileIdentity]
            if let markerLeaf = claim.markerLeaf {
                let container = journal == .preparation ? stage : try root.child("Staging/" + markerLeaf)
                guard container.identity.device == stage.identity.device,
                      try container.read("owner") == Data((disk.libraryID.uuidString + "\n" + markerLeaf).utf8) else {
                    return (nil, "\(url.path) (ownership marker did not match)")
                }
            }
            if let expected = claim.files {
                guard Set(expected.keys) == Self.aceDerivedPaths else {
                    return (nil, "\(url.path) (staged file list did not match)")
                }
                files = try stage.entries(expectedPaths: Self.aceDerivedPaths)
                let matches = journal == .cleanup
                    ? files.allSatisfy { expected[$0.key] == $0.value } : files == expected
                guard matches else { return (nil, "\(url.path) (staged files changed)") }
            } else {
                let allowed = try setAsideStagePaths(journal, stage: stage)
                files = try stage.entries(expectedPaths: allowed)
                guard files.keys.allSatisfy(allowed.contains) else {
                    return (nil, "\(url.path) (unrecognized staging files)")
                }
            }
            guard files.values.allSatisfy({ $0.device == stage.identity.device }) else { throw POSIXError(.EXDEV) }
            if let conflict = try aceStagingConflict(path, journal: journal, name: name, stage: stage, locations: [url]) {
                return (nil, "\(url.path) (\(conflict))")
            }
            try stage.validateLocation()
            return (.init(path: path, identity: stage.identity, parentIdentity: parent.identity, files: files), nil)
        } catch {
            if (error as? POSIXError)?.code == .EXDEV { throw error }
            return (nil, "\(url.path) (missing or unable to verify the staged contents)")
        }
    }

    func validateACESetAsideRecord(_ record: ModelACERecoveryRecord) throws -> (ModelFileIdentity, ACEJournal) {
        try stateDirectory.validateLocation()
        guard record == aceRecoveryRecord(record.name), let identity = record.identity,
              let journal = aceRecoveryFailures[record.name]?.journal else {
            throw ModelLibraryError.integrity("The recovery record selection changed.")
        }
        do { try validateACEJournal(record.name, identity: identity) }
        catch {
            // Stop offering a stale identity while retaining its unresolved issue.
            if let failure = aceRecoveryFailures[record.name] {
                aceRecoveryFailures[record.name] = .init(journal: failure.journal, owner: nil,
                    issue: failure.issue, committed: false, fileIdentity: nil)
                stateDidChange(urgent: true)
            }
            throw error
        }
        return (identity, journal)
    }

    static let aceSetAsideIntentName = "ace-set-aside.json"
    static let unreadableSetAside = "set-aside"

    struct ACEJournalArchive: Codable {
        let directory: ModelFileIdentity
        let readme: ModelFileIdentity
    }

    struct ACESetAsideIntent: Codable {
        let journal: ACEJournal
        let name: String
        let journalIdentity: ModelFileIdentity
        let journalDigest: Data?
        let rootIdentity: ModelFileIdentity
        let archiveName: String
        let archiveIdentity: ModelFileIdentity
        let readmeIdentity: ModelFileIdentity
        // Absent in older intents and when both items share the model-library archive.
        var separateJournalArchive: ACEJournalArchive? = nil
        let stage: ModelACESetAsideConfirmation.Stage?
        var observedJournalPath: String? = nil
        var observedStagePath: String? = nil
    }

    struct ACESetAsideLocations {
        let archive: ModelDirectory
        let journalArchive: ModelDirectory
        let journalParent: ModelDirectory
        let journalIdentity: ModelFileIdentity
        let stageParent: ModelDirectory?
        let stage: ModelDirectory?
    }

    func readACESetAsideIntent() throws -> (ACESetAsideIntent, ModelFileIdentity)? {
        let name = Self.aceSetAsideIntentName
        guard try Self.exists(name, in: stateDirectory) else { return nil }
        let (intent, identity) = try readACEJournal(ACESetAsideIntent.self, name: name)
        guard intent.name == intent.journal.legacyName || intent.journal.scopedID(intent.name) != nil,
              try ModelDirectory.parts(intent.archiveName).count == 1,
              intent.stage.map({ isACEStagingPath($0.path, journal: intent.journal) }) != false else {
            throw ModelLibraryError.integrity("The Set Aside recovery intent has an unexpected path.")
        }
        return (intent, identity)
    }

    func setAsideArchive(_ intent: ACESetAsideIntent, root: ModelDirectory) throws -> ModelDirectory {
        guard (intent.separateJournalArchive == nil) == (root.identity.device == stateDirectory.identity.device) else {
            throw ModelLibraryError.integrity("The Set Aside volume layout changed.")
        }
        guard root.identity.sameNode(intent.rootIdentity) else { throw ModelLibraryError.integrity("The Set Aside library changed.") }
        let archive = try root.child("Set Aside/" + intent.archiveName)
        guard archive.identity.device == root.identity.device else { throw POSIXError(.EXDEV) }
        guard archive.identity.sameNode(intent.archiveIdentity) else { throw ModelLibraryError.integrity("The Set Aside archive changed.") }
        return archive
    }

    func journalArchive(_ intent: ACESetAsideIntent, libraryArchive: ModelDirectory?) throws -> ModelDirectory {
        if let expected = intent.separateJournalArchive {
            try stateDirectory.validateLocation()
            let directory = try stateDirectory.child("Set Aside/" + intent.archiveName)
            guard directory.identity.device == stateDirectory.identity.device,
                  directory.identity.sameNode(expected.directory),
                  try directory.fileIdentity("README.txt") == expected.readme else {
                throw ModelLibraryError.integrity("The recovery record archive changed.")
            }
            return directory
        }
        guard let libraryArchive else { throw ModelLibraryError.unavailable("Model library volume unavailable.") }
        return libraryArchive
    }

    static func sameSetAsideVersion(_ current: ModelFileIdentity, _ expected: ModelFileIdentity) -> Bool {
        current.sameNode(expected) && current.size == expected.size &&
            current.modifiedSeconds == expected.modifiedSeconds && current.modifiedNanoseconds == expected.modifiedNanoseconds
    }

    func setAsideItemParent(_ name: String, original: ModelDirectory, archive: ModelDirectory) throws -> ModelDirectory {
        try original.validateLocation()
        try archive.validateLocation()
        let atOriginal = try Self.exists(name, in: original)
        let atArchive = try Self.exists(name, in: archive)
        guard atOriginal != atArchive else { throw ModelLibraryError.integrity("A Set Aside item is missing or its paths are occupied.") }
        return atOriginal ? original : archive
    }

    // Reading the recovery record must stay bounded even when damaged JSON is unusually large.
    func setAsideJournalDigest(in directory: ModelDirectory, name: String, expected: ModelFileIdentity) throws -> Data {
        let fd = try directory.openFile(name)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard try ModelDirectory.identity(fd, regular: true) == expected, expected.size >= 0 else {
            throw ModelLibraryError.integrity("The recovery record changed before verification.")
        }
        var remaining = expected.size
        var hash = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            guard let block = try handle.read(upToCount: Int(min(remaining, 1024 * 1024))), !block.isEmpty else {
                throw ModelLibraryError.integrity("The recovery record ended during verification.")
            }
            hash.update(data: block)
            remaining -= Int64(block.count)
        }
        guard try ModelDirectory.identity(fd, regular: true) == expected, try directory.fileIdentity(name) == expected else {
            throw ModelLibraryError.integrity("The recovery record changed during verification.")
        }
        return Data(hash.finalize())
    }

    func inspectACESetAside(_ intent: ACESetAsideIntent, root: ModelDirectory) throws -> ACESetAsideLocations {
        let archive = try setAsideArchive(intent, root: root)
        guard try archive.fileIdentity("README.txt") == intent.readmeIdentity else {
            throw ModelLibraryError.integrity("The Set Aside README changed.")
        }
        let records = try journalArchive(intent, libraryArchive: archive)
        let journalParent = try setAsideItemParent(intent.name, original: stateDirectory, archive: records)
        let journalIdentity = try journalParent.fileIdentity(intent.name)
        if journalIdentity != intent.journalIdentity {
            guard Self.sameSetAsideVersion(journalIdentity, intent.journalIdentity), let digest = intent.journalDigest,
                  try setAsideJournalDigest(in: journalParent, name: intent.name, expected: journalIdentity) == digest,
                  try journalParent.fileIdentity(intent.name) == journalIdentity else {
                throw ModelLibraryError.integrity("The Set Aside recovery record changed.")
            }
        }
        let isJournalArchived = journalParent.identity.sameNode(records.identity)
        guard let planned = intent.stage else {
            return .init(archive: archive, journalArchive: records, journalParent: journalParent, journalIdentity: journalIdentity, stageParent: nil, stage: nil)
        }
        let parts = try ModelDirectory.parts(planned.path)
        let leaf = parts[parts.count - 1]
        let original = try root.child(parts.dropLast().joined(separator: "/"))
        guard original.identity.sameNode(planned.parentIdentity), original.identity.device == root.identity.device else {
            throw ModelLibraryError.integrity("The original Set Aside staging parent changed.")
        }
        let current = try setAsideItemParent(leaf, original: original, archive: archive)
        let stage = try current.child(leaf)
        let allowed = try setAsideStagePaths(intent.journal, stage: stage)
        guard Self.sameSetAsideVersion(stage.identity, planned.identity),
              !isJournalArchived || current.identity.sameNode(archive.identity),
              try stage.entries(expectedPaths: allowed) == planned.files else {
            throw ModelLibraryError.integrity("The staged Set Aside directory changed.")
        }
        if let conflict = try aceStagingConflict(planned.path, journal: intent.journal, name: intent.name, stage: stage,
            locations: [original.url.appendingPathComponent(leaf), archive.url.appendingPathComponent(leaf)]) {
            throw ModelLibraryError.integrity(conflict)
        }
        return .init(archive: archive, journalArchive: records, journalParent: journalParent, journalIdentity: journalIdentity, stageParent: original, stage: stage)
    }

    func setAsideStagePaths(_ kind: ACEJournal, stage: ModelDirectory) throws -> Set<String> {
        guard kind == .preparation else { return Self.aceDerivedPaths }
        if try Self.exists("Content", in: stage) {
            let content = try stage.child("Content")
            guard content.identity.device == stage.identity.device else { throw POSIXError(.EXDEV) }
        }
        return Set(Self.aceDerivedPaths.map { "Content/" + $0 }).union(["owner"])
    }

    func verifiedSetAsideJournalURL(_ intent: ACESetAsideIntent, archive: ModelDirectory?) -> URL? {
        let records = try? journalArchive(intent, libraryArchive: archive)
        if let parent = [stateDirectory, records].compactMap({ $0 }).first(where: { directory in
            (try? directory.fileIdentity(intent.name)).map { $0.sameNode(intent.journalIdentity) } == true
        }) {
            return parent.url.appendingPathComponent(intent.name)
        }
        guard let path = intent.observedJournalPath, path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let parent = try? ModelDirectory(url.deletingLastPathComponent()),
              (try? parent.fileIdentity(url.lastPathComponent)).map({ $0.sameNode(intent.journalIdentity) }) == true else { return nil }
        return url
    }

    func verifiedSetAsideStageURL(_ intent: ACESetAsideIntent, root: ModelDirectory?, archive: ModelDirectory?) -> URL? {
        guard let stage = intent.stage, let leaf = try? ModelDirectory.parts(stage.path).last else { return nil }
        let candidates = [root.flatMap { try? $0.child(stage.path) }, archive.flatMap { try? $0.child(leaf) }]
        if let known = candidates.compactMap({ $0 }).first(where: { $0.identity.sameNode(stage.identity) }) { return known.url }
        guard let path = intent.observedStagePath, path.hasPrefix("/"),
              let directory = try? ModelDirectory(URL(fileURLWithPath: path)), directory.identity.sameNode(stage.identity) else { return nil }
        return directory.url
    }

    func saveSetAsideObservedLocations(_ intent: ACESetAsideIntent, identity: ModelFileIdentity, root: ModelDirectory,
                                       archive: ModelDirectory, observed: [String: String]) throws -> ACESetAsideIntent {
        var updated = intent
        let sourceJournal = stateDirectory.url.appendingPathComponent(intent.name).path
        if let observedJournal = observed[sourceJournal], verifiedSetAsideJournalURL(intent, archive: archive)?.path != observedJournal {
            updated.observedJournalPath = observedJournal
        }
        if let stage = intent.stage, let observedStage = observed[root.url.appendingPathComponent(stage.path).path],
           verifiedSetAsideStageURL(intent, root: root, archive: archive)?.path != observedStage {
            updated.observedStagePath = observedStage
        }
        if updated.observedJournalPath != intent.observedJournalPath || updated.observedStagePath != intent.observedStagePath {
            // These paths only help Finder and diagnostics find the same nodes.
            // Resume still verifies the original and archive locations exclusively.
            try stateDirectory.atomicWrite(JSONEncoder().encode(updated), to: Self.aceSetAsideIntentName, beforeRename: {
                try validateACEJournal(Self.aceSetAsideIntentName, identity: identity)
            })
        }
        return updated
    }

    func setAsideLocationsDiagnostic(_ intent: ACESetAsideIntent, root: ModelDirectory?,
                                     observed: [String: String] = [:]) -> String {
        let archive = root.flatMap { try? setAsideArchive(intent, root: $0) }
        var locations = ["Set Aside archive: " + (archive?.url.path ?? "location could not be verified")]
        if intent.separateJournalArchive != nil {
            let records = try? journalArchive(intent, libraryArchive: archive)
            locations.append("Recovery record archive: " + (records?.url.path ?? "location could not be verified"))
        }
        let sourceJournal = stateDirectory.url.appendingPathComponent(intent.name).path
        let actualJournal = verifiedSetAsideJournalURL(intent, archive: archive)?.path ?? observed[sourceJournal]
        locations.append(sourceJournal + " → " + (actualJournal ?? "location could not be verified"))
        if let stage = intent.stage {
            let original = root?.url.appendingPathComponent(stage.path).path ?? stage.path
            let actual = verifiedSetAsideStageURL(intent, root: root, archive: archive)?.path ?? observed[original]
            locations.append(original + " → " + (actual ?? "location could not be verified"))
        }
        return locations.joined(separator: "\n")
    }

    func refreshPendingACESetAside() {
        do {
            guard let (intent, _) = try readACESetAsideIntent() else { return }
            pendingACESetAsideName = intent.name
            let locations = setAsideLocationsDiagnostic(intent, root: libraryRoot)
            let verified: ACESetAsideLocations?
            let diagnostic: String
            do {
                guard let root = libraryRoot else { throw ModelLibraryError.unavailable("Model library volume unavailable.") }
                verified = try inspectACESetAside(intent, root: root)
                diagnostic = locations
            } catch {
                verified = nil
                diagnostic = aceSetAsideDiagnostic(error) + "\n" + locations
            }
            aceRecoveryFailures[intent.name] = .init(journal: intent.journal, owner: nil,
                issue: .init(diagnostic, code: "modelManagement.operationFailed", arguments: ["originalDiagnostic": diagnostic]),
                committed: false, fileIdentity: verified?.journalIdentity)
        } catch {
            pendingACESetAsideName = Self.unreadableSetAside
            let diagnostic = stateDirectory.url.appendingPathComponent(Self.aceSetAsideIntentName).path + "\n" + aceSetAsideDiagnostic(error)
            aceRecoveryFailures[Self.unreadableSetAside] = .init(journal: .preparation, owner: nil,
                issue: .init(diagnostic, code: "modelManagement.operationFailed", arguments: ["originalDiagnostic": diagnostic]),
                committed: false, fileIdentity: nil)
        }
        stateDidChange(urgent: true)
    }

    func planACESetAside(_ record: ModelACERecoveryRecord) throws -> ModelACESetAsideConfirmation {
        guard let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Model library volume unavailable.")
        }
        try validateManagedRoot(root)
        if let (intent, identity) = try readACESetAsideIntent() {
            guard record.name == intent.name, record == aceRecoveryRecord(record.name) else {
                throw ModelLibraryError.integrity("Another Set Aside recovery needs attention first.")
            }
            let current = try inspectACESetAside(intent, root: root)
            guard current.journalIdentity == record.identity else {
                throw ModelLibraryError.integrity("The pending Set Aside recovery record changed.")
            }
            let journalArchived = current.journalParent.identity.sameNode(current.journalArchive.identity)
            let stageArchived = current.stage.map { $0.url.deletingLastPathComponent().path == current.archive.url.path } ?? false
            return .init(record: record, stage: intent.stage, skippedStage: nil, pendingIntent: identity,
                         journalArchived: journalArchived, stageArchived: stageArchived, stageObserved: current.stage?.identity)
        }
        let (identity, journal) = try validateACESetAsideRecord(record)
        let bytes: Data?
        do { bytes = try stateDirectory.read(record.name, maximum: 4 * 1024 * 1024) }
        catch {
            // An oversized journal can still be set aside by identity. Its
            // contents cannot authorize moving a staging directory.
            guard identity.size > 4 * 1024 * 1024 else { throw error }
            bytes = nil
        }
        try validateACEJournal(record.name, identity: identity)
        let (stage, skipped) = try bytes.map { try aceSetAsideStage(journal, name: record.name, bytes: $0, root: root) }
            ?? (nil, "Staging (the record was too large to inspect)")
        if let stage, stage.identity.device != root.identity.device { throw POSIXError(.EXDEV) }
        return .init(record: record, stage: stage, skippedStage: skipped)
    }

    func reclassifyACEJournalsAfterSetAside() {
        do {
            for (journal, name) in try aceJournalNames() {
                if let failure = aceRecoveryFailures[name] {
                    guard failure.owner == nil, !failure.incompleteSetAside else { continue }
                } else if aceJournalOwners[name] != nil { continue }
                recoverACEJournal(journal, name: name, mode: .reclassify)
            }
            aceRecoveryFailures["inventory"] = nil
        } catch {
            retainACERecoveryFailure(error, journal: .preparation, name: "inventory", owner: nil, recordedID: nil)
        }
        stateDidChange(urgent: true)
    }

    struct ACESetAsideItem {
        let parent: ModelDirectory
        let name: String
        let destination: ModelDirectory
        let handle: ModelFileHandle? // Journal file only.
        let directory: ModelDirectory? // Staging directory only.
        let identity: ModelFileIdentity

        var url: URL { parent.url.appendingPathComponent(name) }
        var descriptor: Int32 { handle?.descriptor ?? directory!.descriptor }

        func identity(in parent: ModelDirectory) throws -> ModelFileIdentity? {
            var value = stat()
            if fstatat(parent.descriptor, name, &value, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw ModelDirectory.failure("Inspect the Set Aside item")
            }
            guard value.st_mode & S_IFMT == (handle == nil ? S_IFDIR : S_IFREG),
                  handle == nil || value.st_nlink == 1 else { return nil }
            return .init(value)
        }

        func currentLocation() -> String? {
            for candidate in [parent, destination] {
                if (try? candidate.validateLocation()) != nil,
                   (try? identity(in: candidate)).map({ identity.sameNode($0) }) == true {
                    return candidate.url.appendingPathComponent(name).path
                }
            }
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard buffer.withUnsafeMutableBufferPointer({ fcntl(descriptor, F_GETPATH, $0.baseAddress!) }) == 0 else {
                return nil
            }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            var value = stat()
            guard lstat(path, &value) == 0, identity.sameNode(.init(value)) else { return nil }
            return path
        }
    }

    /// Reserve the same unused transaction name in both locations before publishing either README.
    func makeACESetAsideDirectories(in parent: ModelDirectory, recordsParent: ModelDirectory?, time: String) throws
        -> (library: ModelDirectory, records: ModelDirectory) {
        for sequence in 1...1000 {
            let name = sequence == 1 ? time : "\(time) - \(sequence)"
            try parent.validateLocation()
            if mkdirat(parent.descriptor, name, 0o700) != 0 {
                if errno == EEXIST { continue }
                throw ModelDirectory.failure("Create the Set Aside transaction directory")
            }
            let archive = try parent.child(name)
            guard let recordsParent else { return (archive, archive) }
            do {
                try recordsParent.validateLocation()
                if mkdirat(recordsParent.descriptor, name, 0o700) == 0 {
                    return (archive, try recordsParent.child(name))
                }
                if errno != EEXIST { throw ModelDirectory.failure("Create the recovery record archive") }
            } catch {
                removeEmptySetAsideDirectory(archive, in: parent)
                throw error
            }
            removeEmptySetAsideDirectory(archive, in: parent)
        }
        throw POSIXError(.EEXIST)
    }

    func removeEmptySetAsideDirectory(_ archive: ModelDirectory, in parent: ModelDirectory) {
        let name = archive.url.lastPathComponent
        guard (try? parent.child(name).identity.sameNode(archive.identity)) == true else { return }
        _ = unlinkat(parent.descriptor, name, AT_REMOVEDIR)
    }

    func moveACESetAside(_ item: ACESetAsideItem, from source: ModelDirectory, to destination: ModelDirectory,
                         restoring: Bool = false) throws {
        try source.validateLocation()
        try destination.validateLocation()
        let current = try item.identity(in: source)
        guard let current, restoring ? Self.sameSetAsideVersion(current, item.identity) : item.identity == current else {
            throw ModelLibraryError.integrity("A Set Aside item changed before the move.")
        }
        guard renameatx_np(source.descriptor, item.name, destination.descriptor, item.name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EXDEV { throw POSIXError(.EXDEV) }
            throw ModelDirectory.failure(restoring ? "Restore the Set Aside item" : "Move the Set Aside item")
        }
    }

    func restoreACESetAside(_ moved: [ACESetAsideItem],
                            intent: ACESetAsideIntent) -> [any Error] {
        var failures: [any Error] = []
        for item in moved.reversed() {
            let archive = item.destination
            do {
                try checkpoint("aceSetAside.beforeRestore")
                if item.directory != nil, let planned = intent.stage {
                    let stage = try archive.child(item.name)
                    let paths = try setAsideStagePaths(intent.journal, stage: stage)
                    guard try stage.entries(expectedPaths: paths) == planned.files else {
                        throw ModelLibraryError.integrity("The archived stage changed before rollback.")
                    }
                }
                try moveACESetAside(item, from: archive, to: item.parent, restoring: true)
                try syncACEMove(archive, item.parent, code: "model.fileFailure.syncPublishedState")
            } catch { failures.append(error) }
        }
        return failures
    }

    func prepareACESetAside(_ confirmation: ModelACESetAsideConfirmation, root: ModelDirectory) throws
        -> (ACESetAsideIntent, ModelFileIdentity) {
        let record = confirmation.record
        let (journalIdentity, kind) = try validateACESetAsideRecord(record)
        let digest = try setAsideJournalDigest(in: stateDirectory, name: record.name, expected: journalIdentity)
        try validateACEJournal(record.name, identity: journalIdentity)
        let archiveURL = root.url.appendingPathComponent("Set Aside")
        guard !Self.pathsOverlap(stateDirectory.url.path, archiveURL.path) else { throw POSIXError(.EXDEV) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let time = formatter.string(from: now())
        let parent = try root.child("Set Aside", create: true)
        guard parent.identity.device == root.identity.device else { throw POSIXError(.EXDEV) }
        let separate = stateDirectory.identity.device != root.identity.device
        let recordsParent = separate ? try stateDirectory.child("Set Aside", create: true) : nil
        if let recordsParent, recordsParent.identity.device != stateDirectory.identity.device { throw POSIXError(.EXDEV) }
        let (archive, records) = try makeACESetAsideDirectories(in: parent, recordsParent: recordsParent, time: time)
        let journalPath = stateDirectory.url.appendingPathComponent(record.name).path
        let journalLine = "\(journalPath) → \(record.name)"
        var stageLines: [String] = []
        if let stage = confirmation.stage {
            let url = root.url.appendingPathComponent(stage.path)
            stageLines.append("\(url.path) → \(url.lastPathComponent)")
        }
        if let skipped = confirmation.skippedStage { stageLines.append("Not moved: \(skipped)") }
        func writeNote(in directory: ModelDirectory, items: [String], peer: ModelDirectory?) throws -> ModelFileIdentity {
            var lines = ["Set aside at \(time) (local time).", "", "Planned original paths and archive names:"]
            lines += items.isEmpty ? ["No temporary files are moved here."] : items
            if let peer { lines += ["", "Related Set Aside folder: " + peer.url.path] }
            lines += ["", "The recovery record moves last. Keep this folder while D reports a recovery issue.",
                      "D will no longer read the successfully set-aside items. After the recovery issue clears, you may keep or delete them.", ""]
            try directory.atomicWrite(Data(lines.joined(separator: "\n").utf8), to: "README.txt", replace: false)
            return try directory.fileIdentity("README.txt")
        }

        var ownedNote: ModelFileIdentity?
        var recordsNote: ModelFileIdentity?
        do {
            try checkpoint("aceSetAside.beforeREADME")
            let note = try writeNote(in: archive, items: separate ? stageLines : [journalLine] + stageLines,
                                     peer: separate ? records : nil)
            ownedNote = note
            var separateJournal: ACEJournalArchive?
            if let recordsParent {
                let recordNote = try writeNote(in: records, items: [journalLine], peer: archive)
                recordsNote = recordNote
                try syncACEMove(records, recordsParent, code: "model.fileFailure.syncPublishedState")
                try syncACEMove(recordsParent, stateDirectory, code: "model.fileFailure.syncPublishedState")
                separateJournal = .init(directory: records.identity, readme: recordNote)
            }
            try syncACEMove(archive, parent, code: "model.fileFailure.syncPublishedState")
            try syncACEMove(parent, root, code: "model.fileFailure.syncPublishedState")
            let intent = ACESetAsideIntent(journal: kind, name: record.name, journalIdentity: journalIdentity,
                journalDigest: digest, rootIdentity: root.identity, archiveName: archive.url.lastPathComponent,
                archiveIdentity: archive.identity, readmeIdentity: note, separateJournalArchive: separateJournal, stage: confirmation.stage)
            // This bounded intent is durable before any original item can move.
            try stateDirectory.atomicWrite(JSONEncoder().encode(intent), to: Self.aceSetAsideIntentName, replace: false)
            pendingACESetAsideName = record.name
            return (intent, try stateDirectory.fileIdentity(Self.aceSetAsideIntentName))
        } catch {
            if (try? Self.exists(Self.aceSetAsideIntentName, in: stateDirectory)) != false {
                refreshPendingACESetAside()
            } else {
                removeRestoredACESetAsideArchive(archive, note: ownedNote)
                if separate { removeRestoredACESetAsideArchive(records, note: recordsNote) }
            }
            throw error
        }
    }

    func clearACESetAsideIntent(_ identity: ModelFileIdentity) throws {
        try clearPublicationJournal(Self.aceSetAsideIntentName, expected: identity)
        pendingACESetAsideName = nil
    }

    func incompleteACESetAside(_ error: any Error, failures: [any Error], locations: String,
                               name: String) -> WorkflowIssue {
        let cause = error as NSError
        Self.aceRecoveryLogger.error("ACE Set Aside incomplete domain=\(cause.domain, privacy: .public) code=\(cause.code, privacy: .public)")
        let details = ([error] + failures).map(aceSetAsideDiagnostic).joined(separator: "\n") + "\n" + locations
        let issue = WorkflowIssue(details, code: "modelManagement.operationFailed", arguments: ["originalDiagnostic": details])
        if let pending = aceRecoveryFailures[name] {
            aceRecoveryFailures[name] = .init(journal: pending.journal, owner: nil, issue: issue, committed: false,
                                             fileIdentity: nil, incompleteSetAside: true)
        }
        stateDidChange(urgent: true)
        return issue
    }

    func archiveACESetAside(_ confirmation: ModelACESetAsideConfirmation, root: ModelDirectory) throws {
        let intent: ACESetAsideIntent, intentIdentity: ModelFileIdentity
        if let expected = confirmation.pendingIntent {
            guard let pending = try readACESetAsideIntent(), pending.1 == expected else {
                throw ModelLibraryError.integrity("The Set Aside recovery intent changed after confirmation.")
            }
            (intent, intentIdentity) = pending
        } else {
            (intent, intentIdentity) = try prepareACESetAside(confirmation, root: root)
        }
        let record = confirmation.record
        let archive = try setAsideArchive(intent, root: root)
        let records = try journalArchive(intent, libraryArchive: archive)
        var moved: [ACESetAsideItem] = []
        var items: [ACESetAsideItem] = []
        do {
            let current = try inspectACESetAside(intent, root: root)
            guard current.journalIdentity == record.identity else {
                throw ModelLibraryError.integrity("The Set Aside recovery record changed.")
            }
            let handle = ModelFileHandle(try current.journalParent.openFile(intent.name))
            guard try ModelDirectory.identity(handle.descriptor, regular: true) == current.journalIdentity else {
                throw ModelLibraryError.integrity("The Set Aside recovery record changed.")
            }
            let journal = ACESetAsideItem(parent: stateDirectory, name: intent.name, destination: records, handle: handle,
                                         directory: nil, identity: current.journalIdentity)
            items.append(journal)
            if let planned = intent.stage, let stage = current.stage, let original = current.stageParent {
                guard stage.identity == (confirmation.stageObserved ?? planned.identity) else {
                    throw ModelLibraryError.integrity("The Set Aside stage changed after confirmation.")
                }
                let item = ACESetAsideItem(parent: original, name: stage.url.lastPathComponent,
                                           destination: archive, handle: nil, directory: stage, identity: stage.identity)
                items.append(item)
                if !confirmation.stageArchived {
                    try checkpoint("aceSetAside.beforeMove")
                    try validateACEJournal(Self.aceSetAsideIntentName, identity: intentIdentity)
                    try validateACEJournal(intent.name, identity: current.journalIdentity)
                    let bytes = try current.journalParent.read(intent.name, maximum: 4 * 1024 * 1024)
                    let (owned, _) = try aceSetAsideStage(intent.journal, name: intent.name, bytes: bytes, root: root)
                    guard let owned, owned.files == planned.files, owned.identity == stage.identity,
                          owned.parentIdentity.sameNode(planned.parentIdentity) else {
                        throw ModelLibraryError.integrity("Staging ownership changed during Set Aside.")
                    }
                    try moveACESetAside(item, from: original, to: archive)
                    moved.append(item)
                }
                try syncACEMove(archive, original, code: "model.fileFailure.syncPublishedState")
                try checkpoint("aceSetAside.afterStageSync")
            }
            if !confirmation.journalArchived {
                try checkpoint("aceSetAside.beforeMove")
                try validateACEJournal(Self.aceSetAsideIntentName, identity: intentIdentity)
                let verified = try inspectACESetAside(intent, root: root)
                guard verified.journalIdentity == current.journalIdentity,
                      verified.journalParent.identity.sameNode(stateDirectory.identity),
                      verified.stage.map({ $0.url.deletingLastPathComponent().path == archive.url.path }) != false else {
                    throw ModelLibraryError.integrity("The Set Aside items changed before the journal commit.")
                }
                try moveACESetAside(journal, from: stateDirectory, to: records)
                moved.append(journal)
                try checkpoint("aceSetAside.afterJournalMove")
            }
            try validateACEJournal(Self.aceSetAsideIntentName, identity: intentIdentity)
            guard let archivedJournal = try journal.identity(in: records),
                  Self.sameSetAsideVersion(archivedJournal, journal.identity) else {
                throw ModelLibraryError.integrity("The archived Set Aside journal could not be verified.")
            }
            try syncACEMove(records, stateDirectory, code: "model.fileFailure.syncPublishedState")
        } catch {
            // The journal was moved last, so it must be restored first.
            var failures = restoreACESetAside(moved, intent: intent)
            let restored = (try? inspectACESetAside(intent, root: root)).map {
                $0.journalParent.identity.sameNode(stateDirectory.identity) &&
                    $0.stage.map { $0.url.deletingLastPathComponent().path != archive.url.path } != false
            } == true
            if restored && failures.isEmpty {
                do {
                    try clearACESetAsideIntent(intentIdentity)
                    removeRestoredACESetAsideArchive(archive, note: intent.readmeIdentity)
                    if let separate = intent.separateJournalArchive {
                        removeRestoredACESetAsideArchive(records, note: separate.readme)
                    }
                } catch let retirementError {
                    throw incompleteACESetAside(error, failures: [retirementError],
                        locations: setAsideLocationsDiagnostic(intent, root: root), name: record.name)
                }
                refreshACESetAsideIdentity(record)
                throw error
            }
            let actual = Dictionary(uniqueKeysWithValues: items.compactMap { item in
                item.currentLocation().map { (item.url.path, $0) }
            })
            let updated: ACESetAsideIntent
            do {
                updated = try saveSetAsideObservedLocations(intent, identity: intentIdentity, root: root,
                                                           archive: archive, observed: actual)
            } catch {
                updated = intent
                failures.append(error)
            }
            let locations = setAsideLocationsDiagnostic(updated, root: root, observed: actual)
            throw incompleteACESetAside(error, failures: failures, locations: locations, name: record.name)
        }
        // The original journal is the last moved item. A failure retiring the
        // transaction intent cannot undo the already-synced commit.
        do { try clearACESetAsideIntent(intentIdentity) }
        catch {
            throw incompleteACESetAside(error, failures: [], locations: setAsideLocationsDiagnostic(intent, root: root), name: record.name)
        }
        aceRecoveryFailures[record.name] = nil
        aceJournalOwners[record.name] = nil
        removedACEJournalsAwaitingSync[record.name] = nil
        reclassifyACEJournalsAfterSetAside()
    }

    func removeRestoredACESetAsideArchive(_ archive: ModelDirectory, note: ModelFileIdentity?) {
        let name = archive.url.lastPathComponent
        guard let parent = try? ModelDirectory(archive.url.deletingLastPathComponent()),
              (try? parent.child(name).identity.sameNode(archive.identity)) == true else { return }
        if let note {
            guard (try? archive.entries(expectedPaths: ["README.txt"])) == ["README.txt": note],
                  unlinkat(archive.descriptor, "README.txt", 0) == 0 else { return }
        }
        removeEmptySetAsideDirectory(archive, in: parent)
    }

    func refreshACESetAsideIdentity(_ record: ModelACERecoveryRecord) {
        guard let previous = aceRecoveryFailures[record.name],
              let current = try? stateDirectory.fileIdentity(record.name),
              record.identity?.sameNode(current) == true else { return }
        aceRecoveryFailures[record.name] = .init(journal: previous.journal, owner: previous.owner,
            issue: previous.issue, committed: previous.committed, fileIdentity: current)
        stateDidChange(urgent: true)
    }

    func aceSetAsideFailure(_ error: any Error) -> WorkflowIssue {
        if let issue = error as? WorkflowIssue, issue.arguments?["originalDiagnostic"] != nil { return issue }
        let original = aceSetAsideDiagnostic(error)
        var arguments = ["originalDiagnostic": original]
        if let posix = error as? POSIXError {
            arguments["domain"] = NSPOSIXErrorDomain
            arguments["systemCode"] = String(posix.code.rawValue)
        }
        if let name = pendingACESetAsideName {
            let previous = aceRecoveryFailures[name]?.issue.arguments?["originalDiagnostic"]
            let detail = [original, previous].compactMap { $0 }.joined(separator: "\n")
            arguments["originalDiagnostic"] = detail
            return .init(detail, code: "modelManagement.operationFailed", arguments: arguments)
        }
        return .init(original, code: "model.library.setAsideFailed", arguments: arguments)
    }

    func aceSetAsideDiagnostic(_ error: any Error) -> String {
        if (error as? POSIXError)?.code == .EXDEV {
            return "EXDEV (\(EXDEV)): \(String(cString: strerror(EXDEV)))"
        }
        return error.localizedDescription
    }

    func requireACERecoveryWriteAccess(to directory: ModelDirectory, presentationCode: String) throws {
        try directory.validateLocation()
        guard Darwin.faccessat(directory.descriptor, ".", W_OK | X_OK, 0) == 0 else {
            throw ModelDirectory.failure("Prepare model recovery", presentationCode: presentationCode)
        }
    }
    func syncACERecoveryState() throws {
        try stateDirectory.validateLocation()
        guard fsync(stateDirectory.descriptor) == 0 else {
            throw ModelDirectory.failure("Sync ACE recovery state", presentationCode: "model.fileFailure.syncPublishedState")
        }
    }
    func syncACEMove(_ first: ModelDirectory, _ second: ModelDirectory, code: String) throws {
        guard fsync(first.descriptor) == 0, fsync(second.descriptor) == 0 else {
            throw ModelDirectory.failure("Sync ACE directory move", presentationCode: code)
        }
    }
    func moveACERecoveryDirectory(_ expected: ModelDirectory, from parent: ModelDirectory, leaf: String,
                                  to destination: ModelDirectory, target: String, code: String) throws {
        try expected.validateLocation()
        // Both parents must permit the forward move and its inverse. An ACL
        // can permit removing a child while denying the rollback insertion.
        for directory in [parent, destination] {
            try requireACERecoveryWriteAccess(to: directory, presentationCode: code)
            try ModelDirectory.requireACEEntryChange(directory.descriptor,
                permissions: [ACL_ADD_SUBDIRECTORY, ACL_DELETE_CHILD], code: code)
        }
        try ModelDirectory.requireACEEntryChange(expected.descriptor, permissions: [ACL_DELETE], code: code)
        let anchored = try parent.child(leaf)
        guard anchored.identity.sameNode(expected.identity),
              parent.identity.device == expected.identity.device, destination.identity.device == expected.identity.device else {
            throw ModelLibraryError.integrity("ACE directory move owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        guard renameatx_np(parent.descriptor, leaf, destination.descriptor, target, UInt32(RENAME_EXCL)) == 0 else {
            throw ModelDirectory.failure("Move owned ACE directory", presentationCode: code)
        }
    }
    func aceRecoveryRollbackError(_ error: any Error, rollbackError: any Error) -> WorkflowIssue {
        let issue = WorkflowIssue.presentation(for: error)
        return WorkflowIssue(error.localizedDescription, code: issue?.code ?? "modelManagement.operationFailed",
            arguments: (issue?.arguments ?? [:]).merging(WorkflowIssue.causeArguments(for: rollbackError, name: "additionalCause")) { first, _ in first })
    }
    private func persistACERecovery(_ updated: StoredRecord, purpose: String, apply: () throws -> Void) throws {
        if let indexFailure { throw indexFailure }
        let id = updated.record.id
        var next = disk
        guard let index = next.records.firstIndex(where: { $0.record.id == id }) else {
            throw ModelLibraryError.unavailable("Model record missing.", presentationCode: "model.failure.modelRecordMissing")
        }
        next.records[index] = updated
        next.revision &+= 1
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let checkpoint = self.checkpoint
        try checkpoint(purpose + ".beforeWrite")
        do {
            // Prepare and sync the index payload before changing the model tree.
            // A recovery write failure belongs to this journal, not the download queue.
            try stateDirectory.atomicWrite(encoder.encode(next), to: "index.json", beforeRename: apply, afterRename: {
                try checkpoint(purpose + ".afterRename")
            })
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error { disk = next }
            throw error
        }
        disk = next
    }

    static let aceDerivedPaths = Set(["manifest.json", "resident.safetensors"] + (0..<32).map { String(format: "layer-%03d.safetensors", $0) })

    private struct ACEAttachment: Codable {
        let record: StoredRecord
        let sourceFiles: [String: ModelFileIdentity]
        let stage: String
        let stageRoot: ModelFileIdentity
        let derived: [String: ModelFileIdentity]
    }
    private func recoverACEAttachment(_ journal: ACEAttachment, owner value: StoredRecord, name: String,
                                      identity: ModelFileIdentity, committed: inout Bool) throws {
        guard let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Model library volume unavailable.", presentationCode: "model.failure.libraryVolumeUnavailable")
        }
        let id = value.record.id, entry = try entry(for: id)
        let sourcePaths = Set(entry.files.map(\.path)), prefix = ModelACEPreparation.directory + "/"
        let stage = journal.stage.split(separator: "/", omittingEmptySubsequences: false)
        let derived = Dictionary(uniqueKeysWithValues: journal.derived.map { (prefix + $0.key, $0.value) })
        let combined = journal.sourceFiles.merging(derived) { source, _ in source }
        guard value.record.storage == .managed, journal.record.record.storage == .managed,
              value.record.catalogID == journal.record.record.catalogID, value.record.revision == journal.record.record.revision,
              value.deletion == nil, value.control?.fileState == .verified, ModelACEPreparation.supports(entry),
              value.control?.weightPreparationConsent == ModelACEPreparation.recipe,
              journal.record.control?.preparationRecipe == ModelACEPreparation.recipe,
              sourcePaths == Set(journal.sourceFiles.keys), Set(journal.derived.keys) == Self.aceDerivedPaths,
              combined == journal.record.verifiedFiles, journal.record.control?.requiredPaths == combined.keys.sorted(),
              stage.count == 3, stage[0] == "Staging", stage[2] == "Content",
              value.verifiedFiles == journal.sourceFiles || value.verifiedFiles == journal.record.verifiedFiles else {
            throw ModelLibraryError.integrity("Model preparation publication owner changed; files retained.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        let leaf = String(stage[1]), containerPath = "Staging/" + leaf
        try validateACEPreparationLeaf(leaf)
        let model = try root.child("Installations/" + id.description)
        guard value.verifiedRoot?.sameNode(model.identity) == true, journal.record.verifiedRoot?.sameNode(model.identity) == true,
              try model.requiredTree(paths: Set(journal.sourceFiles.keys)).files == journal.sourceFiles else {
            throw ModelLibraryError.integrity("Model preparation source changed; files retained.", presentationCode: "model.failure.sourceReverificationRequired")
        }
        let isPublished = try Self.exists(ModelACEPreparation.directory, in: model)
        let prepared: ModelDirectory
        if isPublished {
            prepared = try model.child(ModelACEPreparation.directory)
            guard prepared.identity.sameNode(journal.stageRoot),
                  try prepared.entries(expectedPaths: Self.aceDerivedPaths) == journal.derived,
                  try model.entries(expectedPaths: Set(combined.keys)) == combined else {
                throw ModelLibraryError.integrity("Published preparation changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
            }
            committed = value.verifiedFiles == combined && value.control?.preparationRecipe == ModelACEPreparation.recipe
        } else {
            prepared = try root.child(journal.stage)
            guard prepared.identity.sameNode(journal.stageRoot), try prepared.entries(expectedPaths: Self.aceDerivedPaths) == journal.derived else {
                throw ModelLibraryError.integrity("Prepared staging files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
            }
            guard try model.entries(expectedPaths: sourcePaths) == journal.sourceFiles else {
                throw ModelLibraryError.integrity("Published preparation changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
            }
        }
        let intentName = aceJournalName(.preparation, for: id)
        let container: ModelDirectory?
        let intentIdentity: ModelFileIdentity?
        var marker: ModelFileIdentity?
        if let (intent, fileIdentity) = try acePreparationIntent(for: id) {
            guard intent.leaf == leaf, intent.sourceRoot.sameNode(model.identity), intent.sourceFiles == journal.sourceFiles else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
            intentIdentity = fileIdentity
            container = try Self.exists(containerPath, in: root) ? root.child(containerPath) : nil
            if let container {
                marker = try aceStageOwner(in: container, intent: intent)
                let owned = marker.map { ["owner": $0] } ?? [:]
                let content = Dictionary(uniqueKeysWithValues: journal.derived.map { ("Content/" + $0.key, $0.value) })
                let expected = isPublished ? owned : owned.merging(content) { owner, _ in owner }
                guard (isPublished || marker != nil), try container.entries(expectedPaths: Set(expected.keys)) == expected else {
                    throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
                }
            }
        } else {
            let unknownPreparation = aceRecoveryFailures.values.contains { $0.journal == .preparation && $0.owner == nil }
            guard isPublished, !(try Self.exists(containerPath, in: root)), !unknownPreparation else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
            container = nil; intentIdentity = nil
        }
        let (total, overflow) = journal.derived.values.reduce((entry.totalBytes, false)) { result, file in
            let (sum, overflow) = result.0.addingReportingOverflow(UInt64(clamping: file.size))
            return (sum, result.1 || overflow || file.size <= 0)
        }
        guard !overflow, total == journal.record.record.totalBytes, total == journal.record.record.downloadedBytes else {
            throw ModelLibraryError.integrity("Preparation size changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
        }
        let staging = try container.map { _ in try root.child("Staging") }
        if let container, let staging {
            try requireACERecoveryWriteAccess(to: staging, presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
            try requireACERecoveryWriteAccess(to: container, presentationCode: isPublished ?
                "model.fileFailure.removeEmptyModelSubdirectory" : "model.fileFailure.recoverPreparedPublication")
        }
        let publicationCode = "model.fileFailure.recoverPreparedPublication"
        if !isPublished { try requireACERecoveryWriteAccess(to: model, presentationCode: publicationCode) }
        try validateACEJournal(name, identity: identity)
        if let intentIdentity { try validateACEJournal(intentName, identity: intentIdentity) }
        try syncACERecoveryState()
        var updated = value
        // Retain the current user registration and ownership fields.
        updated.verifiedFiles = combined
        updated.control?.preparationRecipe = ModelACEPreparation.recipe
        updated.control?.requiredPaths = combined.keys.sorted()
        updated.record = updated.record.replacingTotalBytes(total)
        updated.record.downloadedBytes = total
        var movedStage = false
        do {
            if !committed {
                try persistACERecovery(updated, purpose: "prepared") {
                    try validateACEJournal(name, identity: identity)
                    if let intentIdentity { try validateACEJournal(intentName, identity: intentIdentity) }
                    if !isPublished {
                        guard let container,
                              try prepared.entries(expectedPaths: Self.aceDerivedPaths) == journal.derived,
                              try model.entries(expectedPaths: sourcePaths) == journal.sourceFiles else {
                            throw ModelLibraryError.integrity("Preparation files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
                        }
                        try moveACERecoveryDirectory(prepared, from: container, leaf: "Content", to: model,
                                                     target: ModelACEPreparation.directory, code: publicationCode)
                        movedStage = true
                        try checkpoint("aceAttachment.afterMove")
                        try syncACEMove(container, model, code: publicationCode)
                    } else {
                        // An interruption can leave the earlier directory rename
                        // visible before its parent directories were synced.
                        try syncACEMove(container ?? (try root.child("Staging")), model, code: publicationCode)
                    }
                    try checkpoint("aceAttachment.beforeIndexRename")
                }
                committed = true
            }
        } catch {
            // An index that reached its atomic rename is authoritative. Before
            // that point, return only this recovery's verified move to its slot.
            if case ModelAtomicWriteError.publishedButUnsynced = error { committed = true; throw error }
            if movedStage, let container {
                do {
                    let moved = try model.child(ModelACEPreparation.directory)
                    guard moved.identity.sameNode(prepared.identity),
                          try moved.entries(expectedPaths: Self.aceDerivedPaths) == journal.derived else {
                        throw ModelLibraryError.integrity("Published preparation changed; files retained.", presentationCode: "model.failure.publishedPreparedModelChanged")
                    }
                    try moveACERecoveryDirectory(moved, from: model, leaf: ModelACEPreparation.directory, to: container,
                                                 target: "Content", code: publicationCode)
                    try syncACEMove(container, model, code: publicationCode)
                } catch let rollbackError {
                    throw aceRecoveryRollbackError(error, rollbackError: rollbackError)
                }
            }
            throw error
        }
        try validateACEJournal(name, identity: identity)
        if let intentIdentity { try validateACEJournal(intentName, identity: intentIdentity) }
        if let container, let staging {
            if let marker { try container.removeKnownFiles(["owner": marker]) }
            try checkpoint("aceStage.afterOwnerRemoval")
            try retireACEStage(container: container, staging: staging, leaf: leaf)
        }
        if let intentIdentity { try retireACEJournal(intentName, identity: intentIdentity) }
        try retireACEJournal(name, identity: identity)
    }
    private struct ACEPreparationIntent: Codable, Equatable {
        let id: ModelID
        let sourceRoot: ModelFileIdentity
        let sourceFiles: [String: ModelFileIdentity]
        let leaf: String
        let containerRoot: ModelFileIdentity
    }
    func validateACEPreparationLeaf(_ leaf: String) throws {
        guard leaf.hasPrefix("ace-"), UUID(uuidString: String(leaf.dropFirst(4))) != nil else {
            throw ModelLibraryError.integrity("Invalid preparation owner.", presentationCode: "model.failure.publicationOwnerChanged")
        }
    }
    private func acePreparationIntent(for id: ModelID) throws -> (ACEPreparationIntent, ModelFileIdentity)? {
        let name = aceJournalName(.preparation, for: id)
        if removedACEJournalsAwaitingSync[name] != nil {
            guard !(try Self.exists(name, in: stateDirectory)) else {
                let error = ModelLibraryError.integrity("A different preparation journal occupies the retired name.",
                    presentationCode: "model.failure.publicationOwnerChanged")
                retainACERecoveryFailure(error, journal: .preparation, name: name, owner: nil, recordedID: nil,
                                         observedIdentity: try? stateDirectory.fileIdentity(name))
                throw error
            }
            try stateDirectory.validateLocation()
            try syncACEJournalRemoval(stateDirectory.descriptor)
            removedACEJournalsAwaitingSync[name] = nil
        }
        guard try Self.exists(name, in: stateDirectory) else { aceJournalOwners[name] = nil; return nil }
        let (value, identity) = try readACEJournal(ACEPreparationIntent.self, name: name)
        try validateACEPreparationLeaf(value.leaf)
        guard value.id == id else {
            throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        return (value, identity)
    }
    private func completedACEStage(for id: ModelID, matching expected: ACEPreparationIntent? = nil) throws -> Bool {
        let pending = try acePreparationIntent(for: id)
        let current = pending?.0
        if let expected, current != expected {
            throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        guard let (intent, identity) = pending, let root = libraryRoot else { return false }
        let name = aceJournalName(.preparation, for: id)
        let source = try resolved(stored(id))
        // Cleanup may have finished immediately before its small journal removal
        // failed. No weights exist at this exact address, so retry only that save.
        if !(try Self.exists("Staging/" + intent.leaf, in: root)) {
            guard source.identity.sameNode(intent.sourceRoot),
                  try source.requiredTree(paths: Set(intent.sourceFiles.keys)).files == intent.sourceFiles else {
                throw ModelLibraryError.integrity("Preparation source changed.", presentationCode: "model.failure.sourceReverificationRequired")
            }
            try retireACEJournal(name, identity: identity); return false
        }
        let container = try root.child("Staging/" + intent.leaf)
        guard source.identity.sameNode(intent.sourceRoot), container.identity.sameNode(intent.containerRoot),
              try source.requiredTree(paths: Set(intent.sourceFiles.keys)).files == intent.sourceFiles else {
            throw ModelLibraryError.integrity("Preparation source changed; files retained.", presentationCode: "model.failure.sourceReverificationRequired")
        }
        if !(try Self.exists("owner", in: container)) {
            guard try container.entries(expectedPaths: []).isEmpty else {
                throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
            }
            try cleanACEStage(container: container, intent: intent)
            try retireACEJournal(name, identity: identity); return false
        }
        guard try Self.exists("Content/manifest.json", in: container) else { return false }
        let stage = try container.child("Content"), files = try ModelACEPreparation.derivedFiles(in: stage, source: source, entry: entry(for: id))
        let identities = try stage.entries(expectedPaths: Set(files.map(\.path)))
        guard Set(identities.keys) == Set(files.map(\.path)), files.allSatisfy({ identities[$0.path]?.size == Int64($0.size) }) else {
            throw ModelLibraryError.integrity("Preparation files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
        }
        return true // Header/closure admission only; full hashes are checked before publication.
    }
    func attachACEFiles(_ id: ModelID, additionOwner: UUID? = nil) async throws {
        try requireIdleWorker(additionOwner: additionOwner); try requireACERecovery(for: id); try Task.checkCancellation()
        let original = try stored(id), entry = try entry(for: id)
        guard ModelACEPreparation.supports(entry), original.record.storage == .managed,
              original.control?.weightPreparationConsent == ModelACEPreparation.recipe else {
            throw ModelLibraryError.unavailable("Explicit model-copy preparation is required.", presentationCode: "modelManagement.local.lowMemoryCopyRequired")
        }
        if original.control?.preparationRecipe == ModelACEPreparation.recipe {
            try validatePreparedACEPackage(original, entry: entry); return
        }
        try requireACELibraryRecoveryCleared()
        guard let converter = acePreparation, let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Explicit model-copy preparation is required.", presentationCode: "modelManagement.local.lowMemoryCopyRequired")
        }
        let source = try resolved(original)
        let resumeComplete = try completedACEStage(for: id)
        let space = try resumeComplete ? 0 : ModelACEPreparation.estimatedDerivedBytes(in: source)
        try requireLocalSpace(space)
        let staging = try root.child("Staging")
        let intent: ACEPreparationIntent
        let container: ModelDirectory
        let intentName = aceJournalName(.preparation, for: id)
        let attachmentName = aceJournalName(.attachment, for: id)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        if let (previous, _) = try acePreparationIntent(for: id) {
            intent = previous; container = try staging.child(previous.leaf)
            guard container.identity.sameNode(previous.containerRoot), source.identity.sameNode(previous.sourceRoot),
                  try source.requiredTree(paths: Set(previous.sourceFiles.keys)).files == previous.sourceFiles else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
        } else {
            let leaf = "ace-" + UUID().uuidString.lowercased()
            container = try staging.child(leaf, create: true)
            try container.atomicWrite(Data((disk.libraryID.uuidString + "\n" + leaf).utf8), to: "owner", replace: false)
            intent = .init(id: id, sourceRoot: source.identity, sourceFiles: original.verifiedFiles, leaf: leaf, containerRoot: container.identity)
            // Persist the bounded recovery address before any large conversion.
            // A later save failure can therefore retain and find complete output.
            do { try stateDirectory.atomicWrite(encoder.encode(intent), to: intentName, replace: false) }
            catch {
                if try Self.exists(intentName, in: stateDirectory) { recoverACEJournal(.preparation, name: intentName) }
                else { try cleanACEStage(container: container, intent: intent) }
                throw error
            }
            aceJournalOwners[intentName] = id
        }
        let owner = Data((disk.libraryID.uuidString + "\n" + intent.leaf).utf8)
        guard try container.read("owner") == owner else { throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged") }
        let stageURL = container.url.appendingPathComponent("Content")
        let lease = ModelUsageLease(id: UUID(), modelID: id, reference: .init(directory: source.url, revision: entry.revision))
        leases[lease.id] = lease
        var drained = true, complete = resumeComplete
        additionBytes = 0
        conversionBytes = space
        aceStaging = resumeComplete ? nil : container
        defer {
            aceStaging = nil
            if drained { release(lease); acePreparationJob = nil; conversionBytes = 0; scheduleDownloads() }
        }
        let job = Task {
            if !resumeComplete { try await converter(source.url, stageURL) }
        }
        acePreparationJob = job
        do {
            try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            conversionBytes = 0
            let stage = try ModelDirectory(stageURL)
            let files = try ModelACEPreparation.derivedFiles(in: stage, source: source, entry: entry)
            let verify = Task.detached { try stage.verify(files) }
            let verified = try await withTaskCancellationHandler { try await verify.value } onCancel: { verify.cancel() }
            complete = true
            try Task.checkCancellation()
            guard try source.requiredTree(paths: Set(original.verifiedFiles.keys)).files == original.verifiedFiles else {
                throw ModelLibraryError.integrity("Model files changed during preparation.", presentationCode: "model.failure.sourceReverificationRequired")
            }
            var published = original
            for (path, identity) in verified { published.verifiedFiles[ModelACEPreparation.directory + "/" + path] = identity }
            published.control?.requiredPaths = published.verifiedFiles.keys.sorted()
            published.control?.preparationRecipe = ModelACEPreparation.recipe
            published.record = published.record.replacingTotalBytes(entry.totalBytes + files.reduce(0) { $0 + $1.size })
            published.record.downloadedBytes = published.record.totalBytes
            let journal = ACEAttachment(record: published, sourceFiles: original.verifiedFiles,
                stage: "Staging/" + intent.leaf + "/Content", stageRoot: stage.identity, derived: verified)
            try checkpoint("aceAttachment.beforeWrite")
            do { try stateDirectory.atomicWrite(encoder.encode(journal), to: attachmentName, replace: false) }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error {
                    aceJournalOwners[attachmentName] = id
                    retainACERecoveryFailure(error, journal: .attachment, name: attachmentName, owner: id, recordedID: id)
                }
                throw error
            }
            try finishACERecovery(.attachment, name: attachmentName, id: id)
        } catch {
            if case InferenceFailure.resourceCleanupUnconfirmed = error { drained = false }
            if drained, !complete, !(try Self.exists(attachmentName, in: stateDirectory)),
               (try? completedACEStage(for: id, matching: intent)) == false {
                // A converter can publish complete Content and then fail while
                // syncing its parent. Retain that exact recoverable output (and
                // any uncertain identity); retry still verifies every hash before
                // publication. Only a proven incomplete stopped stage is retired.
                if try Self.exists("Staging/" + intent.leaf, in: root) {
                    try cleanACEStage(container: container, intent: intent)
                }
                if let (_, identity) = try acePreparationIntent(for: id) {
                    try retireACEJournal(intentName, identity: identity)
                }
            }
            throw error
        }
    }
    private func aceStageOwner(in container: ModelDirectory, intent: ACEPreparationIntent) throws -> ModelFileIdentity? {
        guard container.identity.sameNode(intent.containerRoot) else {
            throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        if try Self.exists("owner", in: container) {
            let identity = try container.fileIdentity("owner")
            guard try container.read("owner") == Data((disk.libraryID.uuidString + "\n" + intent.leaf).utf8),
                  try container.fileIdentity("owner") == identity else {
                throw ModelLibraryError.integrity("Preparation owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
            }
            return identity
        }
        // The exact empty container can remain after owner removal.
        guard try container.entries(expectedPaths: []).isEmpty else {
            throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
        }
        return nil
    }
    private func cleanACEStage(container: ModelDirectory, intent: ACEPreparationIntent) throws {
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        let marker = try aceStageOwner(in: container, intent: intent)
        var expected = marker.map { ["owner": $0] } ?? [:]
        let staging = try root.child("Staging")
        try requireACERecoveryWriteAccess(to: staging, presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
        try requireACERecoveryWriteAccess(to: container, presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
        if try Self.exists("Content", in: container) {
            let unused = try container.child("Content")
            let actual = try unused.entries(expectedPaths: Self.aceDerivedPaths)
            for (path, identity) in actual { expected["Content/" + path] = identity }
            let allowed = Set(expected.keys).union(["Content/manifest.json"])
            guard Set(actual.keys).isSubset(of: Self.aceDerivedPaths),
                  try container.entries(expectedPaths: allowed) == expected else {
                throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
            }
            try requireACERecoveryWriteAccess(to: unused, presentationCode: "model.fileFailure.removeVerifiedModelFile")
            try unused.removeKnownFiles(actual)
            guard unlinkat(container.descriptor, "Content", AT_REMOVEDIR) == 0 else { throw ModelDirectory.failure("Remove preparation staging", presentationCode: "model.fileFailure.removeEmptyModelSubdirectory") }
        } else {
            guard try container.entries(expectedPaths: Set(expected.keys)) == expected else {
                throw ModelLibraryError.unsafePath("Unknown preparation files retained.", presentationCode: "model.failure.copyUnknownStagingRetained")
            }
        }
        if let marker { try container.removeKnownFiles(["owner": marker]) }
        try checkpoint("aceStage.afterOwnerRemoval")
        try retireACEStage(container: container, staging: staging, leaf: intent.leaf)
    }
    func retireACEStage(container: ModelDirectory, staging: ModelDirectory, leaf: String) throws {
        try container.validateLocation(); try staging.validateLocation()
        guard unlinkat(staging.descriptor, leaf, AT_REMOVEDIR) == 0, fsync(staging.descriptor) == 0 else {
            throw ModelDirectory.failure("Remove preparation staging", presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
        }
    }

}

private extension ModelLibrary {
    private func validatePreparedACEPackage(_ copy: StoredRecord, entry: ModelCatalogEntry) throws {
        guard copy.record.storage == .managed, copy.record.catalogID == entry.id, copy.record.revision == entry.revision,
              copy.record.state == .installed, copy.deletion == nil, copy.control?.fileState == .verified,
              copy.control?.preparationRecipe == ModelACEPreparation.recipe, copy.control?.executionCopyID == nil else {
            throw ModelLibraryError.unavailable("The prepared copy changed.", presentationCode: "modelManagement.targetChanged")
        }
        let directory = try resolved(copy)
        let files = try ModelACEPreparation.requiredFiles(in: directory, entry: self.entry(for: copy.record.id))
        guard Set(files.map(\.path)) == Set(copy.verifiedFiles.keys),
              files.allSatisfy({ copy.verifiedFiles[$0.path]?.size == Int64(exactly: $0.size) }) else {
            throw ModelLibraryError.integrity("Prepared model files changed.", presentationCode: "model.failure.preparedExactModelMismatch")
        }
    }

    private func acceptPreparedACEPackage(_ copy: StoredRecord, entry: ModelCatalogEntry) throws {
        try validatePreparedACEPackage(copy, entry: entry)
        if copy.control?.weightPreparationConsent != ModelACEPreparation.recipe {
            mutate(copy.record.id) { $0.control?.weightPreparationConsent = ModelACEPreparation.recipe }
            do { try persist() }
            catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { throw error }
                mutate(copy.record.id) { $0 = copy }; throw error
            }
        }
        if copy.record.registrationState != .registered || copy.control?.automaticRegistrationRevoked == true {
            try registerResource(.init(rawValue: copy.record.id.rawValue))
        }
    }
}

public extension ModelLibrary {
    /// Called only after the runtime selected an actual execution route. No weights
    /// are written while inspecting or waiting for the user's file-use decision.
    func modelFilePreparation(for request: InferenceRequest, entryToken: UUID) throws -> ModelFilePreparationProposal? {
        if let indexFailure { throw indexFailure }
        guard case .audio(let audio) = request.input, case .aceStep15(let ace) = audio.parameters,
              ace.loadingStrategy == .ssdLayered,
              let entry = catalog.first(where: { ModelACEPreparation.supports($0) && $0.revision == request.model.revision }) else { return nil }
        try requireAdmission()
        let directory = try ModelDirectory(request.model.directory)
        try checkACESelection(directory, allowingFinalization: true)
        let known = try knownResource(request.model, physical: directory.identity)
        if let known {
            guard known.record.catalogID == entry.id, known.record.revision == entry.revision else {
                throw ModelLibraryError.unavailable("Model changed.", presentationCode: "model.failure.knownResourceRevisionMismatch")
            }
        }
        if try Self.exists(ModelACEPreparation.directory, in: directory) {
            if let known, known.record.storage == .managed { try validatePreparedACEPackage(known, entry: entry); return nil }
            let files = try ModelACEPreparation.requiredFiles(in: directory, entry: entry)
            let current = try directory.requiredTree(paths: Set(files.map(\.path)))
            guard files.allSatisfy({ current.files[$0.path]?.size == Int64($0.size) }) else { throw ModelLibraryError.integrity("Prepared model files changed.", presentationCode: "model.failure.preparedExactModelMismatch") }
            return nil // Already complete, directly readable exact package: original use is valid.
        }
        if let known { try requireACEFinalizationCleared(for: known.record.id) }
        let tree = try directory.requiredTree(paths: Set(entry.files.map(\.path)))
        guard entry.files.allSatisfy({ tree.files[$0.path]?.size == Int64($0.size) }) else { throw ModelLibraryError.integrity("Model components are incomplete.", presentationCode: "model.failure.preparedExactModelMismatch") }
        let derived = try ModelACEPreparation.estimatedDerivedBytes(in: directory)
        let reusableID = known.flatMap { source -> ModelID? in
            guard source.record.storage == .external, let copy = managedCopy(of: source), copy.record.revision == entry.revision,
                  copy.control?.fileState == .verified, copy.deletion == nil,
                  copy.control?.automaticRegistrationRevoked != true else { return nil }
            return copy.record.id
        }
        if let reusableID { try requireACERecovery(for: reusableID) }
        let reusable = try reusableID.map { try stored($0) }
        let readyCopy = reusable?.control?.preparationRecipe == ModelACEPreparation.recipe
        if let reusable, readyCopy { try validatePreparedACEPackage(reusable, entry: entry) }
        if !readyCopy {
            try requireACELibraryRecoveryCleared()
            guard acePreparation != nil else { throw ModelLibraryError.unavailable("Model preparation engine is unavailable.", presentationCode: "model.failure.preparedValidationUnavailable") }
            if let reusable { _ = try resolved(reusable) }
        }
        let managed = known?.record.storage == .managed
        let preparedCopy = try readyCopy || (reusable.map { try completedACEStage(for: $0.record.id) } ?? false)
        let managedStage = try managed && known.map { try completedACEStage(for: $0.record.id) } == true
        let addition = try addingBytes(preparedCopy || managedStage ? 0 : derived, managed || reusable != nil ? 0 : entry.totalBytes)
        var available: UInt64?
        if let root = libraryRoot {
            try validateManagedRoot(root); var status = statvfs()
            guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("Check model destination space", presentationCode: "model.fileFailure.checkDiskSpace") }
            available = availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize)
        }
        return .init(id: UUID(), entryToken: entryToken, source: request.model, catalogID: entry.id,
            sourceID: known?.record.id, reusableCopyID: reusable?.record.id, destination: libraryRoot?.url.appendingPathComponent("Installations"),
            retainedBytes: try addingBytes(entry.totalBytes, derived), additionalBytes: addition,
            requiredFreeBytes: try localRequiredFreeBytes(addition), availableBytes: available,
            alreadyAuthorized: (managed && known?.control?.weightPreparationConsent == ModelACEPreparation.recipe) || reusable?.control?.weightPreparationConsent == ModelACEPreparation.recipe,
            sourceRoot: directory.identity, sourceTree: tree)
    }
    func localFileSpace(_ selection: ModelLocalFileSelection) throws -> ModelFileSpace? {
        let entry = try catalogEntry(selection.catalogID)
        let scope: ModelScopedLocation, source: ModelDirectory, foreignLibrary: ForeignInstallations?
        if let foreign = selection.foreignSource {
            (scope, foreignLibrary, source) = try openForeignSource(at: selection.directory, installation: selection.rootIdentity,
                revision: selection.revision, foreign: foreign, entry: entry)
        } else {
            (scope, source) = try openSelection(selection)
            foreignLibrary = nil
        }
        defer { withExtendedLifetime((scope, foreignLibrary)) {} }
        guard entry.revision == selection.revision, source.identity.sameNode(selection.rootIdentity) else {
            throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try checkACESelection(source, reusingCopyFor: entry.id)
        func add(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
            let (value, overflow) = lhs.addingReportingOverflow(rhs)
            guard !overflow else { throw ModelLibraryError.invalidCatalog("Model size overflow.", presentationCode: "model.failure.modelSizeOverflow") }
            return value
        }
        func size(_ files: [ModelFile], in directory: ModelDirectory? = nil) throws -> UInt64 {
            if let directory {
                let tree = try directory.requiredTree(paths: Set(files.map(\.path)))
                guard files.allSatisfy({ tree.files[$0.path]?.size == Int64(exactly: $0.size) }) else {
                    throw ModelLibraryError.integrity("Model files changed.", presentationCode: "model.failure.preparedExactModelMismatch")
                }
            }
            return try files.reduce(0) { try add($0, $1.size) }
        }
        let original = disk.records.first {
            $0.record.catalogID == entry.id && $0.record.revision == entry.revision && $0.deletion == nil &&
            $0.verifiedRoot?.sameNode(source.identity) == true &&
            ($0.control?.role == .execution) == selection.prepared
        }
        var retained: UInt64
        var additional: UInt64
        if selection.prepared {
            retained = try size(Self.preparedFiles(in: source, entry: entry), in: source)
            let existing = original.flatMap { owner in
                owner.record.storage == .managed ? owner : disk.records.first {
                    $0.record.storage == .managed && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                    $0.control?.parentResourceID?.modelID == owner.record.id && $0.control?.role == .execution &&
                    $0.control?.fileState == .verified && $0.deletion == nil
                }
            }
            if let existing {
                let directory = try resolved(existing)
                retained = try size(Self.preparedFiles(in: directory, entry: entry), in: directory)
            }
            additional = existing == nil ? retained : 0
        } else if Self.localVideoProfile(entry) != nil {
            guard !selection.needsTextEncoder, let packBytes = Self.preparedPackBytes(for: entry) else { return nil }
            let companionScope = try selection.textEncoderDirectory.map(ModelScopedLocation.init)
            let companion = try companionScope.map { try ModelDirectory($0.url) }
            defer { withExtendedLifetime(companionScope) {} }
            guard !selection.splitVideoSource || companion?.identity == selection.textEncoderRootIdentity else {
                throw ModelLibraryError.integrity("Selected model changed.", presentationCode: "model.failure.selectedFolderChanged")
            }
            _ = try size(selection.splitVideoSource ? Self.videoSourceFiles(entry, prefix: "model/") : entry.files, in: source)
            if selection.splitVideoSource { _ = try size(Self.videoSourceFiles(entry, prefix: "text_encoder/"), in: companion) }
            let roots = [source.identity] + (companion.map { [$0.identity] } ?? [])
            let existing = disk.records.first {
                $0.record.catalogID == entry.id && $0.record.revision == entry.revision && $0.record.storage == .managed &&
                $0.localSourceRoots?.count == roots.count && zip($0.localSourceRoots ?? [], roots).allSatisfy({ $0.sameNode($1) }) &&
                $0.control?.role == .execution && $0.control?.fileState == .verified &&
                $0.control?.automaticRegistrationRevoked != true && $0.deletion == nil
            }
            retained = packBytes
            if let existing {
                let directory = try resolved(existing)
                retained = try size(Self.preparedFiles(in: directory, entry: entry), in: directory)
            }
            additional = existing == nil ? retained : 0
        } else if ModelACEPreparation.supports(entry) {
            let rawBytes = try size(entry.files, in: source)
            let derived = try ModelACEPreparation.estimatedDerivedBytes(in: source)
            let copy = original.flatMap { owner in disk.records.first {
                $0.record.storage == .managed && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                $0.control?.parentResourceID?.modelID == owner.record.id && $0.control?.role == owner.control?.role &&
                $0.control?.fileState == .verified && $0.deletion == nil
            } }
            let sourcePrepared = try Self.exists(ModelACEPreparation.directory, in: source)
            retained = try sourcePrepared ? size(ModelACEPreparation.requiredFiles(in: source, entry: entry), in: source) : add(rawBytes, derived)
            if let copy {
                let directory = try resolved(copy)
                let prepared = try copy.control?.preparationRecipe == ModelACEPreparation.recipe ||
                    (aceLibraryRecoveryIssue == nil && completedACEStage(for: copy.record.id))
                if try prepared && Self.exists(ModelACEPreparation.directory, in: directory) {
                    retained = try size(ModelACEPreparation.requiredFiles(in: directory, entry: entry), in: directory)
                }
                additional = prepared ? 0 : derived
            } else { additional = retained }
        } else {
            let rawBytes = try size(entry.files, in: source)
            let needsPreparation = entry.preparation == .required
            let existing = selection.isForeignInstallation ? independentCopy(for: entry) : original.flatMap { owner in disk.records.first {
                $0.record.storage == .managed && $0.record.catalogID == entry.id && $0.record.revision == entry.revision &&
                $0.control?.parentResourceID?.modelID == owner.record.id &&
                $0.control?.role == (needsPreparation ? .execution : owner.control?.role) &&
                $0.control?.fileState == .verified && $0.deletion == nil
            } }
            // A downloaded raw installation remains in the library after packing.
            // An external original stays outside the managed-retained figure.
            let retainedRaw = needsPreparation && original?.record.storage == .managed ? rawBytes : 0
            if let existing {
                let directory = try resolved(existing)
                let files = needsPreparation ? try Self.preparedFiles(in: directory, entry: entry) : entry.files
                retained = try add(retainedRaw, size(files, in: directory)); additional = 0
            } else {
                let output: UInt64
                if let profile = ModelVideoPreparation.profile(for: entry) {
                    let marker = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "profile": profile,
                        "modelRevision": entry.revision], options: [.sortedKeys])
                    output = try add(rawBytes, UInt64(marker.count))
                } else if needsPreparation {
                    guard let prepared = try Self.localWanPreparationBytes(for: entry) else { return nil }
                    output = prepared
                } else { output = rawBytes }
                retained = try add(retainedRaw, output); additional = output
            }
        }
        var available: UInt64?
        if let root = libraryRoot {
            try validateManagedRoot(root); var status = statvfs()
            guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("Check model destination space", presentationCode: "model.fileFailure.checkDiskSpace") }
            available = availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize)
        }
        // These paths write one private stage and rename it in place. No second
        // publication copy exists; reserve full logical copy fallback plus the
        // same bounded metadata headroom as requireSpace, even on APFS.
        // A completed-copy retry performs no large write. Allow the existing save
        // path to try and report its own real I/O failure instead of reserving a
        // second copy budget (or 64 MiB) before every retry.
        return .init(destination: libraryRoot?.url.appendingPathComponent("Installations"), retainedBytes: retained,
            additionalBytes: additional, requiredFreeBytes: try localRequiredFreeBytes(additional), availableBytes: available)
    }
    /// Fixed original-names-tensor-shards-v1 recipe, not the raw checkpoint size.
    /// 242 BF16 T5 + 825 mixed BF16/F32 DiT + 194 F32 VAE tensor data bytes.
    /// Sizes are tied to the catalog's exact source digests; another recipe must
    /// supply its own accounting rather than inherit this estimate.
    internal static func localWanPreparationBytes(for entry: ModelCatalogEntry) throws -> UInt64? {
        let originals: [ModelFile] = [
            .init(path: "models_t5_umt5-xxl-enc-bf16.pth", size: 11_361_920_418,
                sha256: "7cace0da2b446bbbbc57d031ab6cf163a3d59b366da94e5afe36745b746fd81d"),
            .init(path: "diffusion_pytorch_model.safetensors", size: 5_676_070_424,
                sha256: "96b6b242ca1c2f24e9d02cd6596066fab6d310e2d7538f33ae267cb18d957e8f"),
            .init(path: "Wan2.1_VAE.pth", size: 507_609_880,
                sha256: "38071ab59bd94681c686fa51d75a1968f64e470262043be31f7a094e442fd981")
        ]
        let required = originals + WanTokenizerResource.files.map { ModelFile(path: $0.sourcePath, size: $0.size, sha256: $0.sha256) }
        guard ModelWanPreparation.supports(entry), entry.repository == "Wan-AI/Wan2.1-T2V-1.3B",
              entry.preparation == .required, entry.files.count == required.count,
              required.allSatisfy({ file in entry.files.contains { $0.path == file.path && $0.size == file.size &&
                  $0.sha256 == file.sha256 && $0.digestAlgorithm == .sha256 } }) else { return nil }
        let tensorData: UInt64 = 11_361_820_672 + 2_873_143_552 + 507_570_124
        let tokenizer = WanTokenizerResource.files.reduce(UInt64(0)) { $0 + $1.size }
        // Current fixed tensor headers are at most 120 B; allow 4 KiB each.
        // The manifest reader accepts at most 2 MiB, including conversion stats.
        return tensorData + 1_261 * 4_096 + tokenizer + 2 * 1_024 * 1_024
    }
    func configureFilePreparationLocation(_ url: URL, proposal: ModelFilePreparationProposal) throws -> ModelFilePreparationProposal {
        if let id = proposal.sourceID { try requireACERecovery(for: id) }
        if let id = proposal.reusableCopyID { try requireACERecovery(for: id) }
        try requireACELibraryRecoveryCleared()
        let entry = try catalogEntry(proposal.catalogID), source = try ModelDirectory(proposal.source.directory)
        guard proposal.destination == nil, ModelACEPreparation.supports(entry), proposal.source.revision == entry.revision,
              source.identity.sameNode(proposal.sourceRoot),
              try source.requiredTree(paths: Set(entry.files.map(\.path))) == proposal.sourceTree else {
            throw ModelLibraryError.integrity("The confirmed source changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        if let sourceID = proposal.sourceID {
            let current = try stored(sourceID)
            guard current.record.storage == .external, current.record.revision == entry.revision,
                  current.verifiedRoot?.sameNode(source.identity) == true,
                  current.control?.automaticRegistrationRevoked != true, current.deletion == nil else {
                throw ModelLibraryError.unavailable("The model selection changed.", presentationCode: "modelManagement.targetChanged")
            }
        }
        try configureRoot(at: url, initialPreparationSource: proposal.sourceID)
        guard let root = libraryRoot else { throw ModelLibraryError.libraryLocationRequired }
        var status = statvfs()
        guard fstatvfs(root.descriptor, &status) == 0 else { throw ModelDirectory.failure("Check model destination space", presentationCode: "model.fileFailure.checkDiskSpace") }
        return .init(id: proposal.id, entryToken: proposal.entryToken, source: proposal.source,
            catalogID: proposal.catalogID, sourceID: proposal.sourceID, reusableCopyID: proposal.reusableCopyID,
            destination: root.url.appendingPathComponent("Installations"), retainedBytes: proposal.retainedBytes,
            additionalBytes: proposal.additionalBytes, requiredFreeBytes: proposal.requiredFreeBytes,
            availableBytes: availableBytesOverride ?? UInt64(status.f_bavail) * UInt64(status.f_frsize),
            alreadyAuthorized: proposal.alreadyAuthorized, sourceRoot: proposal.sourceRoot, sourceTree: proposal.sourceTree)
    }
    /// The caller invokes this only after explicit confirmation or saved consent
    /// for this exact managed preparation. A global low-memory preference is not consent.
    func prepareModelFiles(_ proposal: ModelFilePreparationProposal) async throws -> ModelUsageLease {
        try requireAdmission(); try requireIdleWorker(); try Task.checkCancellation()
        let owner = UUID()
        let job = Task { try await performModelFilePreparation(proposal, owner: owner) }
        localAddition = (owner, job)
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        finishLocalAddition(owner)
        return try acquire(result.get())
    }
    private func performModelFilePreparation(_ proposal: ModelFilePreparationProposal, owner: UUID) async throws -> ModelID {
        try requireAdmission(); try Task.checkCancellation()
        if let id = proposal.sourceID { try requireACERecovery(for: id) }
        if let id = proposal.reusableCopyID { try requireACERecovery(for: id) }
        let entry = try catalogEntry(proposal.catalogID), source = try ModelDirectory(proposal.source.directory)
        guard ModelACEPreparation.supports(entry), proposal.source.revision == entry.revision,
              source.identity.sameNode(proposal.sourceRoot), try source.requiredTree(paths: Set(entry.files.map(\.path))) == proposal.sourceTree,
              libraryRoot?.url.appendingPathComponent("Installations") == proposal.destination else {
            throw ModelLibraryError.integrity("The confirmed model or destination changed.", presentationCode: "model.failure.selectedFolderChanged")
        }
        try checkACESelection(source, reusingCopyFor: entry.id)
        if let sourceID = proposal.sourceID {
            let current = try stored(sourceID)
            guard current.record.catalogID == entry.id, current.record.revision == entry.revision,
                  current.verifiedRoot?.sameNode(source.identity) == true,
                  current.control?.automaticRegistrationRevoked != true, current.deletion == nil,
                  current.control?.fileState == .verified else { throw ModelLibraryError.unavailable("The model selection changed.", presentationCode: "modelManagement.targetChanged") }
            let copy = current.record.storage == .managed ? current : managedCopy(of: current)
            if let expected = proposal.reusableCopyID, copy?.record.id != expected {
                throw ModelLibraryError.unavailable("The prepared copy changed.", presentationCode: "modelManagement.targetChanged")
            }
            if let copy, copy.control?.preparationRecipe == ModelACEPreparation.recipe {
                guard copy.control?.automaticRegistrationRevoked != true else {
                    throw ModelLibraryError.unavailable("The prepared copy is no longer registered for use.", presentationCode: "modelManagement.targetChanged")
                }
                try requireACERecoveryCleared(for: copy.record.id)
                try requireACEFinalizationCleared(for: copy.record.id)
                try acceptPreparedACEPackage(copy, entry: entry)
                if sourceID != copy.record.id, current.control?.executionCopyID != copy.record.id {
                    try setExecutionCopy(copy.record.id, for: sourceID)
                }
                return copy.record.id
            }
        }
        try requireACELibraryRecoveryCleared()
        try requireLocalSpace(proposal.additionalBytes)
        additionBytes = proposal.additionalBytes
        defer { additionBytes = 0 }
        let sourceID: ModelID
        if let known = proposal.sourceID { sourceID = known }
        else { sourceID = try await registerExternal(at: source.url, catalogID: entry.id, additionOwner: owner) }
        let copyID: ModelID
        if try stored(sourceID).record.storage == .managed { copyID = sourceID }
        else { copyID = try await copyExistingToLibrary(sourceID, checkpoint: { _ in }, additionOwner: owner) }
        try Task.checkCancellation()
        mutate(copyID) { $0.control?.weightPreparationConsent = ModelACEPreparation.recipe }
        try persist()
        try await attachACEFiles(copyID, additionOwner: owner)
        try Task.checkCancellation()
        guard try stored(sourceID).control?.automaticRegistrationRevoked != true,
              try stored(copyID).control?.automaticRegistrationRevoked != true else {
            throw ModelLibraryError.unavailable("The model selection was removed during preparation. Files are retained.", presentationCode: "modelManagement.targetChanged")
        }
        try registerResource(.init(rawValue: copyID.rawValue))
        if sourceID != copyID {
            try setExecutionCopy(copyID, for: sourceID)
        }
        return copyID
    }
}

private extension ModelLibrary {
    struct ACECleanup: Codable {
        let id: ModelID
        let root: ModelFileIdentity
        let sourceFiles: [String: ModelFileIdentity]
        let derivedRoot: ModelFileIdentity
        let derivedFiles: [String: ModelFileIdentity]
    }
    private func recoverACECleanup(_ value: ACECleanup, owner current: StoredRecord, name: String,
                                   identity: ModelFileIdentity, committed: inout Bool) throws {
        guard let root = libraryRoot else {
            throw ModelLibraryError.unavailable("Model library volume unavailable.", presentationCode: "model.failure.libraryVolumeUnavailable")
        }
        let entry = try entry(for: value.id)
        guard current.record.storage == .managed, current.deletion == nil, ModelACEPreparation.supports(entry),
              current.control?.fileState == .verified else {
            throw ModelLibraryError.busy("Model files are still in use.", presentationCode: "model.failure.modelLeaseActive")
        }
        let directory = try root.child("Installations/" + value.id.description)
        guard directory.identity.sameNode(value.root), current.verifiedRoot?.sameNode(directory.identity) == true,
              Set(value.sourceFiles.keys) == Set(entry.files.map(\.path)),
              try directory.requiredTree(paths: Set(value.sourceFiles.keys)).files == value.sourceFiles else {
            throw ModelLibraryError.integrity("Reconstruction source changed; prepared files retained.", presentationCode: "model.failure.sourceReverificationRequired")
        }
        let publishedLeaf = ModelACEPreparation.directory
        let isPublished = try Self.exists(publishedLeaf, in: directory)
        let prepared = Dictionary(uniqueKeysWithValues: value.derivedFiles.map { (ModelACEPreparation.directory + "/" + $0.key, $0.value) })
        let combined = value.sourceFiles.merging(prepared) { source, _ in source }
        let rawIndexed = current.verifiedFiles == value.sourceFiles && current.control?.preparationRecipe == nil
        guard Set(value.derivedFiles.keys) == Self.aceDerivedPaths,
              (current.verifiedFiles == combined && current.control?.preparationRecipe == ModelACEPreparation.recipe) || (!isPublished && rawIndexed) else {
            throw ModelLibraryError.integrity("Prepared file owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        let live = isPublished ? combined : value.sourceFiles
        let actual = try directory.entries(expectedPaths: Set(live.keys))
        guard actual.allSatisfy({ live[$0.key] == $0.value }) else {
            throw ModelLibraryError.unsafePath("Deletion directory changed; files retained.", presentationCode: "model.failure.deletionDirectoryChanged")
        }
        // The existing journal authenticates a same-volume holding slot using
        // its installation ID and derived directory inode. No new journal payload.
        committed = rawIndexed
        let staging = try root.child("Staging")
        let retiredLeaf = "ace-retired-" + value.id.description
        let hasRetired = try Self.exists(retiredLeaf, in: staging)
        guard !isPublished || !hasRetired else {
            throw ModelLibraryError.integrity("ACE retirement slot is occupied.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        try validateACEJournal(name, identity: identity)
        try syncACERecoveryState()
        if !rawIndexed {
            guard !leases.values.contains(where: { $0.modelID == value.id }) else {
                throw ModelLibraryError.busy("Model files are still in use.", presentationCode: "model.failure.modelLeaseActive")
            }
            let from = isPublished ? directory : staging
            let leaf = isPublished ? publishedLeaf : retiredLeaf
            let derived = try isPublished || hasRetired ? from.child(leaf) : nil
            let owned = try derived.map { try validateACECleanupLeaves($0, record: value, parent: from) }
            let code = "model.fileFailure.removeEmptyModelSubdirectory"
            var updated = current
            updated.verifiedFiles = value.sourceFiles
            updated.control?.preparationRecipe = nil; updated.control?.requiredPaths = nil
            updated.record = updated.record.replacingTotalBytes(entry.totalBytes); updated.record.downloadedBytes = entry.totalBytes
            var moved = false
            do {
                try persistACERecovery(updated, purpose: "aceCleanup") {
                    try validateACEJournal(name, identity: identity)
                    guard try directory.entries(expectedPaths: Set(live.keys)) == actual else {
                        throw ModelLibraryError.unsafePath("Model files changed before ACE retirement.", presentationCode: "model.failure.deletionDirectoryChanged")
                    }
                    if let derived, let owned {
                        guard try derived.entries(expectedPaths: Self.aceDerivedPaths) == owned else {
                            throw ModelLibraryError.unsafePath("Prepared files changed before ACE retirement.", presentationCode: "model.failure.deletionDirectoryChanged")
                        }
                    }
                    if isPublished, let derived {
                        try moveACERecoveryDirectory(derived, from: directory, leaf: publishedLeaf, to: staging, target: retiredLeaf, code: code)
                        moved = true
                        try checkpoint("aceCleanup.afterMove")
                    }
                    if derived != nil { try syncACEMove(directory, staging, code: code) }
                    try checkpoint("aceCleanup.beforeIndexRename")
                }
            } catch {
                if case ModelAtomicWriteError.publishedButUnsynced = error { committed = true; throw error }
                if moved, let derived, let owned {
                    do {
                        let held = try staging.child(retiredLeaf)
                        guard held.identity.sameNode(derived.identity), try held.entries(expectedPaths: Self.aceDerivedPaths) == owned else {
                            throw ModelLibraryError.integrity("ACE retirement directory changed; retained.", presentationCode: "model.failure.deletionDirectoryChanged")
                        }
                        try moveACERecoveryDirectory(held, from: staging, leaf: retiredLeaf, to: directory, target: publishedLeaf, code: code)
                        try syncACEMove(directory, staging, code: code)
                    } catch let rollbackError { throw aceRecoveryRollbackError(error, rollbackError: rollbackError) }
                }
                throw error
            }
            committed = true
        }

        // With the raw model durably indexed, this is disposal of the retired
        // inode. A failure leaves its journal pending without disabling the model.
        try validateACEJournal(name, identity: identity)
        if try Self.exists(retiredLeaf, in: staging) {
            let retired = try staging.child(retiredLeaf)
            let files = try validateACECleanupLeaves(retired, record: value, parent: staging)
            try retired.removeRemainingKnownFiles(value.derivedFiles) { path in
                try checkpoint("aceCleanup.beforeUnlink." + path)
                guard let expected = files[path] else {
                    throw ModelLibraryError.unsafePath("ACE retirement leaf appeared after validation.", presentationCode: "model.failure.deletionDirectoryChanged")
                }
                try retired.requireACELeafRemoval(path, expected: expected)
            }
            try retired.validateLocation()
            guard unlinkat(staging.descriptor, retiredLeaf, AT_REMOVEDIR) == 0 else {
                throw ModelDirectory.failure("Remove retired ACE directory", presentationCode: "model.fileFailure.removeEmptyModelSubdirectory")
            }
        }
        // Also confirm absence left by an earlier unlink whose sync failed.
        try syncACEMove(directory, staging, code: "model.fileFailure.removeEmptyModelSubdirectory")
        try retireACEJournal(name, identity: identity)
    }

    private func validateACECleanupLeaves(_ derived: ModelDirectory, record: ACECleanup,
                                          parent: ModelDirectory) throws -> [String: ModelFileIdentity] {
        guard derived.identity.sameNode(record.derivedRoot) else {
            throw ModelLibraryError.integrity("Prepared file owner changed.", presentationCode: "model.failure.publicationOwnerChanged")
        }
        let files = try derived.entries(expectedPaths: Self.aceDerivedPaths)
        guard files.allSatisfy({ record.derivedFiles[$0.key] == $0.value }) else {
            throw ModelLibraryError.unsafePath("Deletion directory changed; files retained.", presentationCode: "model.failure.deletionDirectoryChanged")
        }
        let code = "model.fileFailure.removeEmptyModelSubdirectory"
        try requireACERecoveryWriteAccess(to: parent, presentationCode: code)
        try requireACERecoveryWriteAccess(to: derived, presentationCode: "model.fileFailure.removeVerifiedFile")
        try ModelDirectory.requireACEEntryChange(parent.descriptor, permissions: [ACL_DELETE_CHILD], code: code)
        try ModelDirectory.requireACEEntryChange(derived.descriptor, permissions: [ACL_DELETE, ACL_DELETE_CHILD], code: code)
        for (path, identity) in files { try derived.requireACELeafRemoval(path, expected: identity) }
        return files
    }
}

public extension ModelLibrary {
    func recoveryRecordRevealURL(_ record: ModelACERecoveryRecord) throws -> URL {
        try stateDirectory.validateLocation()
        guard record.stateDirectory == stateDirectory.url else {
            throw ModelLibraryError.integrity("The recovery record location changed.")
        }
        if let (intent, _) = try? readACESetAsideIntent(), intent.name == record.name {
            let archive = libraryRoot.flatMap { try? setAsideArchive(intent, root: $0) }
            if let journal = verifiedSetAsideJournalURL(intent, archive: archive) { return journal }
            if let stage = verifiedSetAsideStageURL(intent, root: libraryRoot, archive: archive) { return stage }
            if let archive {
                if (try? archive.fileIdentity("README.txt")) == intent.readmeIdentity {
                    return archive.url.appendingPathComponent("README.txt")
                }
                return archive.url
            }
        }
        if let identity = record.identity, (try? stateDirectory.fileIdentity(record.name)) == identity {
            return stateDirectory.url.appendingPathComponent(record.name)
        }
        return stateDirectory.url
    }

    func confirmableACESetAside(_ record: ModelACERecoveryRecord) throws -> ModelACESetAsideConfirmation {
        do { return try planACESetAside(record) }
        catch { throw aceSetAsideFailure(error) }
    }

    func setAsideACERecoveryRecord(_ confirmation: ModelACESetAsideConfirmation) throws {
        do {
            try requireAdmission()
            try requireIdleWorker()
            try Task.checkCancellation()
            let current = try planACESetAside(confirmation.record)
            guard let root = libraryRoot, current.stage == confirmation.stage,
                  current.skippedStage == confirmation.skippedStage, current.pendingIntent == confirmation.pendingIntent,
                  current.stageObserved == confirmation.stageObserved, current.stageArchived == confirmation.stageArchived,
                  current.journalArchived == confirmation.journalArchived else {
                throw ModelLibraryError.integrity("The staging directory changed after confirmation was presented.")
            }
            // Keep validation, moves, rollback, and failure publication in one
            // actor turn. Other model operations cannot enter between renames.
            try archiveACESetAside(confirmation, root: root)
        } catch { throw aceSetAsideFailure(error) }
    }
}

public extension ModelLibrary {
    func clearRebuildableModelFiles(_ resource: ModelResourceID, expected: ModelResource? = nil) async throws {
        try requireAdmission(); try requireIdleWorker()
        let id = resource.modelID
        let wasCleaning = aceRecoveryFailures.values.contains { $0.journal == .cleanup && $0.owner == id }
        try requireACERecovery(for: id); try requireACELibraryRecoveryCleared()
        let original = try stored(id), entry = try entry(for: id)
        if wasCleaning, original.control?.preparationRecipe == nil { return }
        try requireReviewedResource(resource, expected)
        guard original.record.storage == .managed, original.control?.preparationRecipe == ModelACEPreparation.recipe,
              !leases.values.contains(where: { $0.modelID == id }) else { throw ModelLibraryError.busy("Model files are still in use or are not owned preparation files.", presentationCode: "model.failure.modelLeaseActive") }
        let directory = try resolved(original)
        cleanupReservations.insert(id)
        defer { cleanupReservations.remove(id); scheduleDownloads() }
        let verify = Task.detached { try directory.verifyRequired(entry.files) }
        let source = try await withTaskCancellationHandler { try await verify.value } onCancel: { verify.cancel() }
        try Task.checkCancellation()
        let prepared = try directory.child(ModelACEPreparation.directory)
        let files = original.verifiedFiles.reduce(into: [String: ModelFileIdentity]()) { result, pair in
            let prefix = ModelACEPreparation.directory + "/"
            if pair.key.hasPrefix(prefix) { result[String(pair.key.dropFirst(prefix.count))] = pair.value }
        }
        guard !files.isEmpty, try prepared.entries(expectedPaths: Set(files.keys)) == files else {
            throw ModelLibraryError.integrity("Prepared files changed; files retained.", presentationCode: "model.failure.preparedRecoveryFilesChanged")
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let name = aceJournalName(.cleanup, for: id)
        do {
            try stateDirectory.atomicWrite(encoder.encode(ACECleanup(id: id, root: directory.identity,
                sourceFiles: source.files, derivedRoot: prepared.identity, derivedFiles: files)), to: name, replace: false)
        } catch {
            if case ModelAtomicWriteError.publishedButUnsynced = error {
                aceJournalOwners[name] = id
                retainACERecoveryFailure(error, journal: .cleanup, name: name, owner: id, recordedID: id)
            }
            throw error
        }
        try finishACERecovery(.cleanup, name: name, id: id)
    }
}
