import DCore
import CryptoKit
import Darwin
import Darwin.sys.acl
import DInference
import Foundation
import OSLog
import Synchronization

public actor ModelLibrary {
    struct FileProgress: Codable, Sendable {
        var completed: UInt64
        var identity: ModelFileIdentity
        var entityTagDigest: Data?
    }
    struct StoredRecord: Codable, Sendable {
        typealias CodingKeys = ModelRecordKeysV2
        var record: ModelRecord
        var bookmark: Data?
        var foreignGrant: ModelLocalFileSelection.ForeignGrant?
        var recipeIdentity: String?
        var precedingRecipeIdentity: String?
        var needsTokenizerUpgrade: Bool?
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
    struct LocalPublication: Codable { let record: StoredRecord; let stagePath: String? }
    struct PreparedPublication: Codable {
        let record: StoredRecord
        let parentBookmark: Data
        let parentIdentity: ModelFileIdentity
        let stageLeaf: String
        let finalLeaf: String
    }
    struct RetiredLocation: Codable, Sendable { let url: URL; let root: ModelFileIdentity? }
    struct DeletionIntent: Codable, Sendable {
        let path: String
        let root: ModelFileIdentity
        let files: [String: ModelFileIdentity]
    }
    struct DiskState: Codable {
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
    let now: @Sendable () -> Date
    let sleepUntil: @Sendable (Date) async throws -> Void
    private let credentialServices: ModelCredentialServices
    let checkpoint: @Sendable (String) throws -> Void
    let conversions: ModelConversionTable
    var attachmentJob: Task<Void, Error>?
    let stateDirectory: ModelDirectory
    private let stateLock: ModelFileHandle
    /// Immutable for the lifetime of this owner. An unavailable index never
    /// becomes a fresh, writable library, even on shutdown or root selection.
    public nonisolated let indexFailure: ModelLibraryError?
    let catalog: [ModelCatalogEntry]
    let transport: any ModelRangeTransport
    let sourceBaseURL: URL?
    let availableBytesOverride: UInt64?
    private var inlineDownloadCredential: ModelDownloadCredential?
    private var credentialIntent = UUID()
    var disk: DiskState { didSet { stateDidChange() } }
    var rootScope: ModelScopedLocation?
    var connectionID = UUID()
    var libraryRoot: ModelDirectory?
    var preparedRecoveryIssue: (id: ModelID, message: String, code: String?, arguments: [String: String]?)?
    var attachmentRecoveryFailures: [String: AttachmentRecoveryFailure] = [:]
    var pendingAttachmentSetAsideName: String?
    var attachmentJournalOwners: [String: ModelID] = [:]
    // The exact journal was unlinked, but its parent directory still needs syncing.
    var removedAttachmentJournalsAwaitingSync: [String: ModelFileIdentity] = [:]
    var libraryLock: ModelFileHandle?
    var externalScopes: [ModelID: ModelScopedLocation] = [:]
    typealias ForeignRead = (scope: ModelScopedLocation, library: ForeignInstallations, source: ModelDirectory)
    var foreignReads: [UUID: ForeignRead] = [:]
    var localInspections: [UUID: Task<[ModelLocalFileSelection], any Error>] = [:]
    var workers: [ModelID: Task<Void, Never>] = [:]
    var leases: [UUID: ModelUsageLease] = [:] { didSet { stateDidChange() } }
    var preparationJobs: [ModelID: (job: Task<URL, any Error>, lease: ModelUsageLease, scope: ModelScopedLocation)] = [:]
    var accepting = true
    var queueError: String? { didSet { queueErrorCode = nil; queueErrorArguments = nil; stateDidChange(urgent: true) } }
    var queueErrorCode: String?
    var queueErrorArguments: [String: String]?
    var retryWake: Task<Void, Never>?
    var activeDownload: (task: UUID, attempt: UUID, generation: UUID, resource: ModelID)?
    var queuePausing = false
    var cleanupReservations: Set<ModelID> = []
    var cancelledOperations: Set<ModelID> = []
    var localRegistrationFailures: [ModelID: any Error] = [:]
    var copyJob: Task<[String: ModelFileIdentity], any Error>?
    // One explicit local-add command spans verification, copy/preparation and
    // registration. Phase workers still own their existing leases and guards.
    var localAddition: (id: UUID, job: Task<ModelID, any Error>)?
    var downloadPreparationID: UUID?
    // Conversion jobs cannot share a worker. Reserve their remaining peak on
    // the library volume until the owning job confirms cleanup.
    // Detached conversion reports only completed files. One job owns the
    // reservation until drain, even after the last byte has reached the volume.
    nonisolated let conversionReservation = ConversionReservation()
    var additionBytes: UInt64 = 0
    var downloadPreparedValidator: (@Sendable (URL) async throws -> ModelReference)?
    var currentCopy: ModelCopyProgress? { didSet { stateDidChange() } }
    var copyKnownFiles: [String: ModelFileIdentity] = [:]
    var copyKnownDirectories: [String: ModelFileIdentity] = [:]
    static let chunkBytes: UInt64 = 16 * 1024 * 1024

    static let invalidIndex = ModelLibraryError.integrity("模型库索引版本无效或记录重复，原文件已保留。", presentationCode: "model.failure.libraryIndexInvalid")
    static let missingRecord = ModelLibraryError.unavailable("模型记录不存在。", presentationCode: "model.failure.modelRecordMissing")

    // encodeIfPresent drops explicit nulls. Accept that only for known optional
    // fields at their own level, never for a future field whose value is null.
    private static let nullableStartupFields: [[String]: Set<String>] = [
        []: ["rootBookmark", "rootURL", "rootIdentity", "rootVolumeUUID", "rootDeviceBeforeRemount",
             "downloadCredentialBookmark", "downloadCredentialAccount", "downloads", "queueState"],
        ["localPublication"]: ["stagePath"],
        ["records"]: ["bookmark", "foreignGrant", "recipeIdentity", "precedingRecipeIdentity", StoredRecord.CodingKeys.needsTokenizerUpgrade.rawValue,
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

    public init(stateDirectory: URL, conversions: ModelConversionTable = .init()) async throws {
        try await self.init(stateDirectory: stateDirectory, catalog: ModelCatalog.entries(), conversions: conversions)
    }

    /// Keep the same locked owner in every workbench session. Only index
    /// validation can degrade here. Lock, catalog and publication failures throw.
    public init(workbenchStateDirectory: URL, conversions: ModelConversionTable = .init()) async throws {
        try await self.init(stateDirectory: workbenchStateDirectory, catalog: ModelCatalog.entries(),
                            conversions: conversions, tolerateInvalidIndex: true)
    }

    /// Internal seams use tiny deterministic catalogs and loopback HTTP; production is fixed and HTTPS-only.
    init(stateDirectory: URL, catalog: [ModelCatalogEntry],
         transport: any ModelRangeTransport = URLSessionModelRangeTransport(), sourceBaseURL: URL? = nil, availableBytesOverride: UInt64? = nil,
         conversions: ModelConversionTable = .init(),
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
        self.conversions = conversions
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
            let cause = DIssue.presentation(for: error)?.code
            let code = cause == "model.library.indexNewer" || cause == "model.library.indexMissing"
                ? cause : "model.library.indexRecovery"
            indexFailure = .unavailable(error.localizedDescription, presentationCode: code,
                                        arguments: DIssue.causeArguments(for: error))
            self.catalog = []
            disk = DiskState(downloads: [])
            accepting = false
            return
        }
        indexFailure = nil
        self.catalog = catalog
        disk = index.state
        let originalIndex = index.original
        let updatedSourceInventory = index.updatedSourceInventory
        if index.correctedSources, let originalIndex {
            try Self.backUpIndex(originalIndex, in: directory, for: updatedSourceInventory ? .sourceInventory : .sourceURLs, checkpoint: checkpoint)
        }
        if let bookmark = disk.rootBookmark {
            do {
                let scope = try ModelScopedLocation.restore(bookmark)
                try attachRoot(scope, create: false)
            } catch { libraryRoot = nil; rootScope = nil }
        }
        try recoverLocalPublication()
        recoverAttachmentJournalsAtStartup()
        do { try recoverPreparedPublication() }
        catch {
            if let id = index.pendingPreparedID { preparedRecoveryIssue = (id, error.localizedDescription, DIssue.presentation(for: error)?.code ?? "modelManagement.operationFailed", DIssue.presentation(for: error)?.arguments) }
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
        if index.migratedTokenizers, let originalIndex {
            try Self.backUpIndex(originalIndex, in: directory, for: .tokenizer, checkpoint: checkpoint)
        }
        if disk.schemaVersion == 1, let originalIndex {
            try Self.backUpIndex(originalIndex, in: directory, for: .versionOne, checkpoint: checkpoint)
        }
        disk.schemaVersion = 2
        disk.queueState = .waitingForResume
        try persist()
    }

    private struct StartupIndex {
        let state: DiskState
        let original: Data?
        let pendingPreparedID: ModelID?
        let correctedSources: Bool
        let updatedSourceInventory: Bool
        let migratedTokenizers: Bool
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
        var migratedTokenizersIDs = Set<ModelID>()
        var correctedSourceIDs = Set<ModelID>()
        var updatedSourceInventory = false
        for index in disk.records.indices {
            let value = disk.records[index]
            guard let current = catalog.first(where: { $0.id == value.record.catalogID }), current.revision == value.record.revision else {
                throw ModelLibraryError.integrity("模型索引与固定目录不一致。", presentationCode: "model.failure.modelIndexMismatch")
            }
            let legacy = try Self.previousInventory(value, current: current)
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
                    if try legacy != nil || Self.isSourceCorrection(from: recorded, to: current) {
                        if legacy != nil {
                            updatedSourceInventory = true
                            if !Self.ownsRetiredScripts(value) {
                                disk.records[index].record = value.record.replacingTotalBytes(current.totalBytes)
                            }
                        }
                        correctedSourceIDs.insert(value.record.id)
                        disk.records[index].precedingRecipeIdentity = recorded
                        disk.records[index].recipeIdentity = identity
                    } else {
                    guard try Self.requiresTokenizerMigration(from: recorded, to: entry) else {
                        throw ModelLibraryError.integrity("固定下载配方已改变；保留已有文件，拒绝混合断点。", presentationCode: "model.failure.downloadRecipeChanged")
                    }
                    migratedTokenizersIDs.insert(value.record.id)
                    disk.records[index].precedingRecipeIdentity = recorded
                    disk.records[index].recipeIdentity = identity
                    disk.records[index].needsTokenizerUpgrade = true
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
                try Self.requireVersionOneRecipe(entry)
                disk.records[index].recipeIdentity = identity
            }
            if disk.records[index].control == nil {
                let complete = [.installed, .preparationRequired].contains(value.record.state)
                disk.records[index].control = .init(fileState: complete ? .verified : .partial,
                    origin: value.record.storage == .external ? .local : .legacy)
            }
            disk.records[index].record.activeLeaseCount = 0
            if !migratedTokenizersIDs.contains(value.record.id), [.queued, .downloading, .pausing, .verifying, .publishing].contains(value.record.state) {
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
            let priorSource = try Self.previousDownloadEntry(resource, task: task, catalog: catalog)
            if migratedTokenizersIDs.contains(task.resourceID.modelID) || correctedSourceIDs.contains(task.resourceID.modelID) || priorSource != nil,
               task.recipeIdentity == resource.precedingRecipeIdentity,
               !task.state.isTerminal, let recipe = resource.recipeIdentity {
                task = task.upgradingRecipe(recipe); task.state = .paused
                disk.downloads![index] = task
                disk.records[resourceIndex].control?.downloadOwner = .init(task)
                disk.revision &+= 1
            }
            // A terminal receipt can still predate the companion URL correction.
            let historicalSource = try priorSource.map { old in
                try task.state.isTerminal && resource.precedingRecipeIdentity == Self.recipeIdentity(old)
                    && task.recipeIdentity == Self.recipeIdentity(Self.legacySourceEntry(old))
            } ?? false
            guard task.catalogID == resource.record.catalogID,
                  task.recipeIdentity == resource.recipeIdentity || (task.state.isTerminal && task.recipeIdentity == resource.precedingRecipeIdentity) || historicalSource,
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
                            correctedSources: !correctedSourceIDs.isEmpty, updatedSourceInventory: updatedSourceInventory,
                            migratedTokenizers: !migratedTokenizersIDs.isEmpty)
    }

    // One owner, no lifecycle timer. Subscription and initial memory snapshot are
    // installed in the same actor turn. A bounded newest buffer preserves current
    // terminal state even when a consumer is busy reconciling a previous update.
    private var observers: [UUID: AsyncStream<ModelLibrarySnapshot>.Continuation] = [:]
    var publication: Task<Void, Never>?
    private var publicationIsUrgent = false
    var progressMutation = false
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
    func stateDidChange(urgent: Bool = false) {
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
    func checkAvailabilityNow(ids: Set<ModelID>?) {
        availabilityCheckCount += 1
        // A prepared copy can be offline even when its source is accessible, or
        // vice versa. Refresh both records before judging a selected installation.
        let ids = ids.map { selected in
            selected.union(disk.records.compactMap { item in
                selected.contains(item.record.id) ? item.control?.executionCopyID : nil
            })
        }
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
            if let pending = installationRecoveryIssue(record.id) {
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
                     attachmentRecoveryIssue: libraryAttachmentIssue,
                     attachmentRecoveryRecord: attachmentLibraryRecoveryName.flatMap(attachmentRecoveryRecord),
                     attachmentRecoveryModelIDs: Set(attachmentRecoveryFailures.values.filter { !$0.committed }.compactMap(\.owner)),
                     attachmentFinalizationIssues: attachmentFinalizationIssues, inventory: catalog)
    }

    // Replacing one connected token with another must invalidate access checks.
    public private(set) var downloadCredentialVersion = UUID()

    func checkCredentialVersion(_ expected: UUID?) throws {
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
    var downloadCredential: ModelDownloadCredential? {
        if let inlineDownloadCredential { return inlineDownloadCredential }
        if let account = disk.downloadCredentialAccount { return .init(keychainAccount: account, read: credentialServices.read) }
        return disk.downloadCredentialBookmark.map { .init(bookmark: $0) }
    }

    public func configureRoot(at selected: URL) throws {
        try configureRoot(at: selected, initialPreparationSource: nil)
    }
    func configureRoot(at selected: URL, initialPreparationSource: ModelID?, expectedIdentity: ModelFileIdentity? = nil) throws {
        try requireAdmission()
        // A first destination does not move any managed bytes. Only the source
        // held by this explicit preparation proposal may remain in use.
        let firstPreparation = initialPreparationSource.map { source in
            libraryRoot == nil && disk.rootURL == nil && disk.rootBookmark == nil &&
            !disk.records.contains(where: { $0.record.storage == .managed }) &&
            leases.values.allSatisfy { $0.modelID == source }
        } ?? false
        guard localAddition == nil, workers.isEmpty, preparationJobs.isEmpty, copyJob == nil, attachmentJob == nil,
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
    public func install(catalogID: String) throws -> ModelID {
        try requireOffered(catalogID)
        if let existing = disk.records.first(where: { $0.record.catalogID == catalogID && $0.record.storage == .managed && $0.control?.fileState == .verified && $0.deletion == nil }) {
            try requireAttachmentRecovery(for: existing.record.id)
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
        try requireAttachmentRecovery(for: id)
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
        try requireAttachmentRecovery(for: id)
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
        let attachment = try ModelAttachment.ifDeclared(recipe)
        let prepare = prior?.hasPreparationConsent == true || (postAction == .register && attachment != nil)
        let extra = prepare ? recipe.additionalPreparationBytes ?? 0 : 0
        let needed = try addingBytes(remainingDownload(value, entry: recipe), extra)
        try requireSpace(addingBytes(needed, reservedDownloadBytes(excluding: prior?.id)))
        try content.removeKnownFiles(actual)
        mutate(id) { $0.files = [:]; $0.record.downloadedBytes = 0; $0.publicationRoot = nil }
        try persist()
        _ = try continuePartial(.init(rawValue: id.rawValue), postAction: postAction, resumeQueue: resumeQueue)
    }
}
