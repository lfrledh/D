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

    static func isWanTokenizerUpgrade(from recorded: String, to entry: ModelCatalogEntry) throws -> Bool {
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
    static func isACESourceCorrection(from recorded: String, to entry: ModelCatalogEntry) throws -> Bool {
        guard entry.id == "ace-step-1.5-xl-sft-f32-no-lm",
              let frozen = try ModelCatalog.entries().first(where: { $0.id == entry.id }), entry == frozen else { return false }
        return try recipeIdentity(legacyACESourceEntry(entry)) == recorded
    }
}
