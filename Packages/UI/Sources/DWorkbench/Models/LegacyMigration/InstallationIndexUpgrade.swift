import Darwin
import DInference
import Foundation

/// Before any resumable write, keep the exact pre-conversion index. A previous
/// backup is acceptable only when byte-for-byte identical.
extension ModelLibrary {
    enum IndexBackup {
        case sourceURLs, sourceInventory, tokenizer, versionOne

        var description: (event: String, filename: String, conflict: ModelLibraryError) {
            switch self {
            case .sourceInventory: ("aceDataInventory.backup", "index.ace-data-v1.backup.json",
                .integrity("ACE source backup differs; existing files and index were not replaced.", presentationCode: "model.failure.aceSourceBackupConflict"))
            case .sourceURLs: ("aceSourceCorrection.backup", "index.ace-source-v1.backup.json",
                .integrity("ACE source backup differs; existing files and index were not replaced.", presentationCode: "model.failure.aceSourceBackupConflict"))
            case .tokenizer: ("wanTokenizerMigration.backup", "index.wan-tokenizer-v1.backup.json",
                .integrity("Wan 升级备份已存在且内容不同，未修改索引。", presentationCode: "model.failure.wanUpgradeBackupConflict"))
            case .versionOne: ("migration.backup", "index.v1.backup.json",
                .integrity("旧索引备份已存在且内容不同；原索引未修改。", presentationCode: "model.failure.legacyIndexBackupConflict"))
            }
        }
    }

    static func backUpIndex(_ original: Data, in directory: ModelDirectory, for migration: IndexBackup,
                            checkpoint: (String) throws -> Void) throws {
        let backup = migration.description
        try checkpoint(backup.event)
        if try exists(backup.filename, in: directory) {
            guard try directory.read(backup.filename, maximum: 32 * 1024 * 1024) == original else {
                throw backup.conflict
            }
        } else {
            try directory.atomicWrite(original, to: backup.filename)
        }
    }

    static func requiresTokenizerMigration(from recorded: String, to entry: ModelCatalogEntry) throws -> Bool {
        guard let frozen = try ModelCatalog.entries().first(where: { $0.id == "wan21-t2v-1.3b-bf16" }),
              entry == frozen, entry.files.count == 7 else { return false }
        let old = ModelCatalogEntry(id: entry.id, title: entry.title, repository: entry.repository, revision: entry.revision,
            files: Array(entry.files.prefix(3)), workflowProfileID: entry.workflowProfileID,
            workflowIdentity: entry.workflowIdentity, preparation: entry.preparation)
        return try recipeIdentity(old) == recorded
    }

    /// Only the eleven fixed companion-file URLs change. Local paths, bytes,
    /// digests, model identity and preparation are identical; no content rewrite.
    static func legacySourceEntry(_ entry: ModelCatalogEntry) -> ModelCatalogEntry {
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
    static func isSourceCorrection(from recorded: String, to entry: ModelCatalogEntry) throws -> Bool {
        guard entry.id == "ace-step-1.5-xl-sft-f32-no-lm",
              let frozen = try ModelCatalog.entries().first(where: { $0.id == entry.id }), entry == frozen else { return false }
        return try recipeIdentity(legacySourceEntry(entry)) == recorded
    }

    enum ModelRecordKeysV2: String, CodingKey {
        case record
        case bookmark
        case foreignGrant
        case recipeIdentity
        case precedingRecipeIdentity
        case needsTokenizerUpgrade = "needsWanTokenizerUpgrade"
        case files
        case verifiedFiles
        case verifiedDirectories
        case verifiedRoot
        case localSourceRoots
        case publicationRoot
        case control
        case deletion
        case retiredLocations
    }

    static func ownsRetiredScripts(_ value: StoredRecord) -> Bool {
        value.record.catalogID == LegacyDecoderInventory.catalogID && LegacyDecoderInventory.legacyCode.contains {
            value.verifiedFiles[$0.path] != nil || value.files[$0.path] != nil
        }
    }

    // A managed installation retains its exact verified tree (including old
    // script inodes). Only the two previously shipped recipes may own them.
    static func previousInventory(_ value: StoredRecord, current: ModelCatalogEntry) throws -> ModelCatalogEntry? {
        guard current.id == LegacyDecoderInventory.catalogID,
              current == (try ModelCatalog.entries().first { $0.id == current.id }) else { return nil }
        let recorded = try value.recipeIdentity == recipeIdentity(current) ? value.precedingRecipeIdentity : value.recipeIdentity
        guard let recorded else { return nil }
        let old = LegacyDecoderInventory.legacyInstallation(current)
        guard try recorded == recipeIdentity(old) || recorded == recipeIdentity(legacySourceEntry(old)) else { return nil }
        return old
    }

    static func requireVersionOneRecipe(_ entry: ModelCatalogEntry) throws {
        // v1 persisted only Klein's fixed single-repository SHA-256 recipe.
        guard let legacy = try? ModelCatalog.flux2(), entry.id == ModelCatalog.flux2ID,
              entry.repository == "mzbac/FLUX.2-klein-4B-q8",
              entry.revision == "ef52ee019fd1d0e75ae4deb40476ba65989716d7",
              entry.files == legacy.files,
              entry.files.allSatisfy({ $0.digestAlgorithm == .sha256 && $0.sourceRepository == nil && $0.sourceRevision == nil && $0.remotePath == nil }) else {
            throw ModelLibraryError.integrity("旧索引缺少下载配方身份，拒绝恢复。", presentationCode: "model.failure.legacyRecipeIdentityMissing")
        }
    }

    func resumeTokenizerMigration(_ id: ModelID, entry: ModelCatalogEntry, candidate: ModelDirectory) async throws {
        if try stored(id).needsTokenizerUpgrade == true {
            let stored = try stored(id)
            guard ModelConvertedPackage.applies(entry), stored.record.storage == .managed,
                  stored.control?.role != .execution, !leases.values.contains(where: { $0.modelID == id }),
                  let previous = stored.precedingRecipeIdentity,
                  try Self.requiresTokenizerMigration(from: previous, to: entry) else {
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
    }

    func validateResumedInventory(_ entry: ModelCatalogEntry, id: ModelID) throws {
        if entry.id == LegacyDecoderInventory.catalogID {
            // A pre-upgrade stage can retain complete pinned leaves. Never
            // fetch, truncate or publish a partial historical script.
            let progress = try stored(id).files
            guard entry.files.filter({ $0.path.hasSuffix(".py") }).allSatisfy({
                progress[$0.path]?.completed == $0.size
            }) else {
                throw ModelLibraryError.integrity("固定下载配方已改变；保留已有文件，拒绝混合断点。", presentationCode: "model.failure.downloadRecipeChanged")
            }
        }
    }

    static func requireRelocatableArchive(_ previous: StoredRecord) throws {
        guard !(previous.needsTokenizerUpgrade == true && previous.control?.role == .execution) else {
            throw ModelLibraryError.unavailable("旧 Wan 执行包缺少独立分词资源。请补齐原始资源并重新准备执行包；旧文件未修改。", presentationCode: "model.failure.wanTokenizerUpgradeRequired")
        }
    }

    static func previousDownloadEntry(_ resource: StoredRecord, task: ModelDownloadTask,
                                      catalog: [ModelCatalogEntry]) throws -> ModelCatalogEntry? {
        let priorSource: ModelCatalogEntry?
        if resource.record.catalogID == LegacyDecoderInventory.catalogID, task.recipeIdentity != resource.recipeIdentity {
            guard let current = catalog.first(where: { $0.id == resource.record.catalogID }) else { throw Self.invalidIndex }
            priorSource = try Self.previousInventory(resource, current: current)
        } else { priorSource = nil }
        return priorSource
    }

    static func verifiedCopyInventory(_ verifiedSource: StoredRecord, entry: ModelCatalogEntry) throws -> [String: ModelFileIdentity] {
        var expectedFiles = verifiedSource.verifiedFiles
        if try Self.previousInventory(verifiedSource, current: entry) != nil {
            for file in LegacyDecoderInventory.legacyCode { expectedFiles.removeValue(forKey: file.path) }
        }
        return expectedFiles
    }

    @discardableResult public func continueTokenizerUpgrade(_ resource: ModelResourceID, expected: ModelResource? = nil) throws -> ModelDownloadTask {
        let value = try stored(resource.modelID)
        if let expected {
            guard expected.id == resource, expected.control.downloadOwner == value.control?.downloadOwner,
                  expected.record.state == value.record.state else {
                throw ModelLibraryError.busy("下载任务已改变，请重新查看当前任务。", presentationCode: "model.failure.downloadTaskChanged")
            }
        }
        guard value.needsTokenizerUpgrade == true, value.control?.requiresTokenizerUpgrade == true,
              value.control?.role != .execution, let old = value.precedingRecipeIdentity,
              try Self.requiresTokenizerMigration(from: old, to: entry(for: resource.modelID)) else {
            throw ModelLibraryError.unavailable("该资源没有待补齐的分词资源。", presentationCode: "model.failure.tokenizerUpgradeNotPending")
        }
        return try continuePartial(resource, resumeQueue: false)
    }

    // A bookmark written before installation IDs could only refer to this recipe.
    func registerLegacyBookmark(at url: URL) async throws -> ModelID {
        try await registerExisting(at: url, catalogID: ModelCatalog.flux2ID)
    }

    /// Before operation fields, only this exact recipe could be selected as
    /// the application's image installation. A profile by itself grants nothing.
    static func imageWithoutWorkflowFields(_ candidate: ModelCatalogEntry) -> Bool {
        guard candidate.workflowIdentity == nil, candidate.workflowProfileID == nil,
              let old = try? ModelCatalog.flux2(), candidate.imageProfile == old.imageProfile,
              candidate.id == old.id, candidate.repository == old.repository,
              candidate.revision == old.revision, candidate.files == old.files,
              candidate.preparation == old.preparation, !candidate.localPreparedOnly else { return false }
        return true
    }
}
