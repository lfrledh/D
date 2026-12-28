import CryptoKit
import Darwin
import Foundation
import OSLog

// Explicit versions observed in the project and archive inventory. Only the
// current writer accepts new work. A future writer must opt its predecessor
// into this table after confirming a lossless migration and recovery path.
enum LegacyProjectLayout {
    case single, documents, notebooks

    static let byVersion: [Int: Self] = [
        1: .single,
        2: .documents, 3: .documents, 4: .documents, 5: .documents,
        6: .documents, 7: .documents, 8: .documents, 9: .documents,
        10: .notebooks, 11: .notebooks, 12: .notebooks,
        // 13–15 never had a supported upgrade to the current workflow archive.
        16: .notebooks, 17: .notebooks, 18: .notebooks, 19: .notebooks, 20: .notebooks
    ]
}

/// Internal fault injection points exercise actual durable migration boundaries in CPU tests.
enum ProjectMigrationCheckpoint: Sendable, CaseIterable {
    case backupDurable, chatBackupStaged, beforePublication, manifestStaged, publicationDurable
}

extension ProjectStore {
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
}

extension ProjectFiles {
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
        guard let layout = LegacyProjectLayout.byVersion[legacy.schemaVersion] else {
            throw ProjectStoreError.unsupportedSchema(legacy.schemaVersion)
        }
        try validate(legacy, allowingLegacySchema: true)
        var migrated = legacy
        migrated.schemaVersion = ProjectManifest.currentSchemaVersion
        // Only formats predating text-sources lack notebooks. Schema10 already owns
        // authoritative snapshots and immutable prompt history, which must survive.
        if layout != .notebooks {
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
}
