import DInference
import Darwin
import Foundation
import Testing
@testable import DWorkbench

@Suite("Durable v1 to v2 project migration")
struct ProjectMigrationTests {
    private enum Interrupted: Error { case afterBoundary }

    @Test func r52RejectWrongInstanceBeforeMigration() async throws {
        try await withFixture { fixture in
            let (original, _) = try await prepareLegacy(fixture)
            await #expect(throws: ProjectStoreError.externalModification) {
                _ = try await ProjectStore.open(at: fixture.project, expectedInstanceID: UUID())
            }
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.manifestFilename)) == original)
            #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename).path))
        }
    }

    // Change only the last checkpoint relative to the backupDurable conflict control.
    // A successful earlier comparison cannot authorize replacing the editor's bytes.
    @Test func r5MigrationExternalEditAtBeforePublication() async throws {
        try await withFixture { fixture in
            let (original, _) = try await prepareLegacy(fixture)
            var json = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            json["name"] = "An external editor's change"
            let changed = try JSONSerialization.data(withJSONObject: json)
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            await #expect(throws: ProjectStoreError.externalModification) {
                _ = try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { point in
                    if point == .beforePublication { try changed.write(to: file, options: .atomic) }
                })
            }
            #expect(try Data(contentsOf: file) == changed)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename)) == original)
        }
    }

    @Test func r5MigrationBackupChangedBeforePublication() async throws {
        try await withFixture { fixture in
            let (original, _) = try await prepareLegacy(fixture)
            let backup = fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename)
            let changed = Data("foreign backup".utf8)
            await #expect(throws: ProjectStoreError.externalModification) {
                _ = try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { point in
                    if point == .beforePublication { try changed.write(to: backup, options: .atomic) }
                })
            }
            #expect(try Data(contentsOf: backup) == changed)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.manifestFilename)) == original)
        }
    }

    @Test func r5V19SpaceFailureRetriesAndBackupRestoresLegacyState() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Legacy")
            var legacy = try await store.saveDraft(ProjectDraft(prompt: "Keep this draft"))
            try await store.close()
            legacy.schemaVersion = 19
            let original = try JSONEncoder().encode(legacy)
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            try original.write(to: file)
            let backup = fixture.project.appendingPathComponent(ProjectStore.versionNineteenBackupFilename)
            await #expect(throws: POSIXError.self) {
                _ = try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { point in
                    if point == .beforePublication { throw POSIXError(.ENOSPC) }
                })
            }
            #expect(try Data(contentsOf: file) == original)
            #expect(try Data(contentsOf: backup) == original)
            let migrated = try await ProjectStore.open(at: fixture.project)
            #expect(await migrated.snapshot().draft == legacy.draft)
            try await migrated.close()
            let published = try Data(contentsOf: file)
            // Exercise rollback only on an independent synthetic copy.
            let copy = fixture.directory.appendingPathComponent("Rollback.dproject")
            try FileManager.default.copyItem(at: fixture.project, to: copy)
            let restoredFile = copy.appendingPathComponent(ProjectStore.manifestFilename)
            try Data(contentsOf: backup).write(to: restoredFile, options: .atomic)
            let restored = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: restoredFile))
            try ProjectFiles.validate(restored, allowingLegacySchema: true)
            #expect(restored == legacy)
            let retried = try await ProjectStore.open(at: copy)
            #expect(await retried.snapshot().revision == legacy.revision + 1)
            #expect(await retried.snapshot().draft == legacy.draft)
            try await retried.close()
            #expect(try Data(contentsOf: file) == published)
        }
    }

    @Test func r5CompactV19FitsEvenWhenPrettyPrintingDoesNot() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "A")
            var legacy = await store.snapshot()
            try await store.close()
            legacy.schemaVersion = 19
            let limit = 32 * 1024 * 1024
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            // Leave room for a different fractional timestamp, but not for indentation.
            let padding = limit - 64 - (try encoder.encode(legacy).count)
            legacy.name += String(repeating: "x", count: padding)
            let original = try encoder.encode(legacy)
            try #require(original.count == limit - 64)
            encoder.outputFormatting.insert(.prettyPrinted)
            try #require(try encoder.encode(legacy).count > limit)
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            try original.write(to: file)
            let migrated = try await ProjectStore.open(at: fixture.project)
            let after = await migrated.snapshot()
            #expect(after.schemaVersion == ProjectManifest.currentSchemaVersion)
            #expect(after.name.utf8.elementsEqual(legacy.name.utf8))
            #expect(try Data(contentsOf: file).count <= limit)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.versionNineteenBackupFilename)) == original)
            try await migrated.close()
            let reopened = try await ProjectStore.open(at: fixture.project)
            #expect(await reopened.snapshot().revision == legacy.revision + 1)
            try await reopened.close()
            legacy.name += String(repeating: "x", count: 65)
            #expect(throws: ProjectStoreError.self) { _ = try ProjectFiles.manifestData(legacy) }
        }
    }

    #if DEBUG
    @Test func r5LocationLostDuringWriteCannotCommitToDetachedRoot() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Existing")
            let value = await store.snapshot()
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            let original = try Data(contentsOf: file)
            let moved = fixture.directory.appendingPathComponent("Moved.dproject")
            await #expect(throws: ProjectStoreError.self) {
                try await store.checkManifestInterruption(value) {
                    try FileManager.default.moveItem(at: fixture.project, to: moved)
                }
            }
            try FileManager.default.moveItem(at: moved, to: fixture.project)
            #expect(try Data(contentsOf: file) == original)
            try await store.close()
        }
    }

    @Test func r5CommitChecksExactBaseAfterTemporaryCreation() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Existing")
            let value = await store.snapshot()
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            // Whitespace alone bypasses a comparison of decoded values.
            let changed = try Data(contentsOf: file) + Data([0x0a])
            await #expect(throws: ProjectStoreError.externalModification) {
                try await store.checkManifestInterruption(value) { try changed.write(to: file) }
            }
            #expect(try Data(contentsOf: file) == changed)
            #expect(await store.snapshot().revision == value.revision)
            try await store.close(preserveExternalChanges: true)
        }
    }
    #endif

    @Test func r5CleanupDoesNotUnlinkReusedTemporaryNameAfterRename() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Existing")
            try await store.close()
            let root = try ProjectFiles.openDirectory(fixture.project)
            defer { Darwin.close(root) }
            let other = Data("unrelated file".utf8)
            var partial: URL?
            do {
                try ProjectFiles.publish(in: root, name: "target", replacing: false, afterRename: {
                    try other.write(to: try #require(partial), options: .withoutOverwriting)
                    throw POSIXError(.EIO)
                }) { _ in
                    let names = try FileManager.default.contentsOfDirectory(atPath: fixture.project.path)
                    let name = try #require(names.first { $0.hasPrefix(".d-") && $0.hasSuffix(".partial") })
                    partial = fixture.project.appendingPathComponent(name)
                }
                Issue.record("Missing directory sync interruption")
            } catch let error as POSIXError { #expect(error.code == .EIO) }
            let path = try #require(partial)
            #expect(try Data(contentsOf: path) == other)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent("target")).isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func r5ReplacedPartialIsNeitherPublishedNorCleanedUp(interrupt: Bool) async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "Existing")
            try await store.close()
            let root = try ProjectFiles.openDirectory(fixture.project)
            defer { Darwin.close(root) }
            let other = Data("unrelated file".utf8)
            var partial: URL?
            do {
                try ProjectFiles.publish(in: root, name: "target", replacing: false) { _ in
                    let names = try FileManager.default.contentsOfDirectory(atPath: fixture.project.path)
                    let name = try #require(names.first { $0.hasPrefix(".d-") && $0.hasSuffix(".partial") })
                    let path = fixture.project.appendingPathComponent(name)
                    partial = path
                    try other.write(to: path, options: .atomic)
                    if interrupt { throw POSIXError(.ENOSPC) }
                }
                Issue.record("Published a substituted partial")
            } catch let error as POSIXError {
                #expect(interrupt && error.code == .ENOSPC)
            } catch ProjectStoreError.externalModification {
                #expect(!interrupt)
            }
            let path = try #require(partial)
            #expect(try Data(contentsOf: path) == other)
            #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("target").path))
        }
    }

    @Test(arguments: ["0", "-"])
    func migrationPreservesOriginalBytesIDsConditionsAndMedia(seedText: String) async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "旧项目")
            let draft = ProjectDraft(prompt: "Unfinished\n创作条件", randomSeed: false, seedText: seedText)
            _ = try await store.saveDraft(draft)
            let request = fixture.request(seed: 0)
            _ = try await store.enqueue(request: request)
            let image = try fixture.publishPNG(jobID: request.id)
            let before = try await store.complete(id: request.id, result: .init(
                artifacts: [.init(url: image, mediaType: "image/png")], metadata: ["model.revision": "exact fixture revision"]))
            try await store.close()
            let imageBytes = try Data(contentsOf: image)
            let original = try legacyBytes(before)
            let manifestURL = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            try original.write(to: manifestURL)
            let copy = fixture.project.deletingLastPathComponent().appendingPathComponent("Verified.dproject")
            let lock = fixture.project.appendingPathComponent(".project.lock")
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: lock.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path) }
            await #expect(throws: (any Error).self) { _ = try await ProjectStore.open(at: fixture.project) }
            try await ProjectBackup.copyReadOnlyProject(at: fixture.project, to: copy)
            #expect(try Data(contentsOf: manifestURL) == original)
            let writable = try await ProjectStore.open(at: copy)
            let snapshot = await writable.snapshot()
            #expect(snapshot.instanceID != before.instanceID && snapshot.id == before.id)
            #expect(snapshot.draft == draft)
            #expect(try Data(contentsOf: copy.appendingPathComponent(snapshot.assets[0].relativePath)) == imageBytes)
            try await writable.close()
            await #expect(throws: (any Error).self) { try await ProjectBackup.copyReadOnlyProject(at: fixture.project, to: copy) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
            let migrated = try await ProjectStore.open(at: fixture.project)
            let after = await migrated.snapshot()
            #expect(after.schemaVersion == ProjectManifest.currentSchemaVersion)
            #expect(after.id == before.id)
            #expect(after.name == before.name)
            #expect(after.createdAt == before.createdAt)
            #expect(after.revision == before.revision + 1)
            #expect(after.documents.count == 1)
            #expect(after.activeDocumentID == before.id)
            #expect(after.draft == draft)
            #expect(after.activeDocument?.sourceAssetID == nil)
            #expect(after.activeDocument?.adoptedAssetID == nil)
            #expect(after.jobs[0].id == before.jobs[0].id)
            #expect(after.jobs[0].documentID == before.id)
            #expect(after.jobs[0].request == before.jobs[0].request)
            #expect(after.jobs[0].state == .completed)
            #expect(after.jobs[0].resultMetadata == before.jobs[0].resultMetadata)
            #expect(after.assets[0].id == before.assets[0].id)
            #expect(after.assets[0].relativePath == before.assets[0].relativePath)
            #expect(after.assets[0].metadata == before.assets[0].metadata)
            #expect(!after.assets[0].isFavorite)
            #expect(after.assets[0].note.isEmpty)
            #expect(try Data(contentsOf: image) == imageBytes)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename)) == original)
            let migratedBytes = try Data(contentsOf: manifestURL)
            try await migrated.close()
            let reopened = try await ProjectStore.open(at: fixture.project)
            #expect(await reopened.snapshot() == after)
            #expect(try Data(contentsOf: manifestURL) == migratedBytes)
            #expect(try Data(contentsOf: image) == imageBytes)
            try await reopened.close()
        }
    }

    @Test func interruptionAfterDurableBackupRetriesWithStableDocumentIdentity() async throws {
        try await withFixture { fixture in
            let (original, identity) = try await prepareLegacy(fixture)
            await #expect(throws: Interrupted.self) {
                try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { point in
                    if point == .backupDurable { throw Interrupted.afterBoundary }
                })
            }
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.manifestFilename)) == original)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename)) == original)
            let reopened = try await ProjectStore.open(at: fixture.project)
            #expect(await reopened.snapshot().activeDocumentID == identity)
            #expect(await reopened.snapshot().documents.count == 1)
            try await reopened.close()
        }
    }

    @Test func actualPublicationWriteFailureAfterBackupLeavesVersionOneRecoverable() async throws {
        try await withFixture { fixture in
            let (original, _) = try await prepareLegacy(fixture)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.project.path) }
            await #expect(throws: ProjectStoreError.self) {
                try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { point in
                    if point == .beforePublication {
                        // Fault occurs after the real backup + fsync. The actual v2 temporary
                        // file creation fails in production publication code with EACCES.
                        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.project.path)
                    }
                })
            }
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.manifestFilename)) == original)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename)) == original)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.project.path)
            let reopened = try await ProjectStore.open(at: fixture.project)
            #expect(await reopened.snapshot().schemaVersion == ProjectManifest.currentSchemaVersion)
            try await reopened.close()
        }
    }

    @Test func interruptionAfterPublicationReopensVersionTwoWithoutMigratingAgain() async throws {
        try await withFixture { fixture in
            let (original, identity) = try await prepareLegacy(fixture)
            await #expect(throws: Interrupted.self) {
                try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { point in
                    if point == .publicationDurable { throw Interrupted.afterBoundary }
                })
            }
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            let published = try Data(contentsOf: file)
            #expect(published != original)
            #expect(try JSONDecoder().decode(ProjectManifest.self, from: published).activeDocumentID == identity)
            let reopened = try await ProjectStore.open(at: fixture.project)
            #expect(await reopened.snapshot().revision == 1)
            #expect(try Data(contentsOf: file) == published)
            try await reopened.close()
        }
    }

    @Test(arguments: ["different-content", "symlink", "directory"])
    func preexistingBackupIsNeverOverwrittenOrFollowed(kind: String) async throws {
        try await withFixture { fixture in
            let (original, _) = try await prepareLegacy(fixture)
            let backup = fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename)
            let outside = fixture.directory.appendingPathComponent("outside-original")
            let outsideBytes = Data("Keep this user's file".utf8)
            try outsideBytes.write(to: outside)
            switch kind {
            case "different-content": try outsideBytes.write(to: backup)
            case "symlink": try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: outside)
            default: try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            }
            await #expect(throws: ProjectStoreError.self) { try await ProjectStore.open(at: fixture.project) }
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.manifestFilename)) == original)
            #expect(try Data(contentsOf: outside) == outsideBytes)
            if kind == "different-content" { #expect(try Data(contentsOf: backup) == outsideBytes) }
            if kind == "symlink" { #expect(try FileManager.default.destinationOfSymbolicLink(atPath: backup.path) == outside.path) }
            if kind == "directory" { #expect(try backup.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true) }
        }
    }

    @Test func backupWriteFailureLeavesSoleLegacyManifestUnchanged() async throws {
        try await withFixture { fixture in
            let (original, _) = try await prepareLegacy(fixture)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.project.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.project.path) }
            await #expect(throws: ProjectStoreError.self) { try await ProjectStore.open(at: fixture.project) }
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.manifestFilename)) == original)
            #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename).path))
        }
    }

    @Test func externalModificationAfterBackupStopsPublicationAndPreservesBothVersions() async throws {
        try await withFixture { fixture in
            let (original, _) = try await prepareLegacy(fixture)
            var contents = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            contents["name"] = "An external editor's change"
            let changed = try JSONSerialization.data(withJSONObject: contents)
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            await #expect(throws: ProjectStoreError.externalModification) {
                try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { point in
                    if point == .backupDurable { try changed.write(to: file, options: .atomic) }
                })
            }
            #expect(try Data(contentsOf: file) == changed)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename)) == original)
            // Retrying cannot silently replace an older immutable backup with this edit.
            await #expect(throws: ProjectStoreError.self) { try await ProjectStore.open(at: fixture.project) }
            #expect(try Data(contentsOf: file) == changed)
        }
    }

    @Test func invalidLegacyReferencesAreRejectedBeforeWritingBackup() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "损坏的旧任务")
            let request = fixture.request()
            _ = try await store.enqueue(request: request)
            var invalid = await store.snapshot()
            invalid.jobs[0].artifactIDs = [UUID()]
            try await store.close()
            let original = try legacyBytes(invalid)
            let file = fixture.project.appendingPathComponent(ProjectStore.manifestFilename)
            try original.write(to: file)
            await #expect(throws: ProjectStoreError.self) { try await ProjectStore.open(at: fixture.project) }
            #expect(try Data(contentsOf: file) == original)
            #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent(ProjectStore.versionOneBackupFilename).path))
        }
    }

    private func prepareLegacy(_ fixture: ProjectFixture) async throws -> (Data, UUID) {
        let store = try await ProjectStore.create(at: fixture.project, name: "迁移边界")
        let manifest = await store.snapshot()
        try await store.close()
        let data = try legacyBytes(manifest)
        try data.write(to: fixture.project.appendingPathComponent(ProjectStore.manifestFilename))
        return (data, manifest.id)
    }

    private func legacyBytes(_ manifest: ProjectManifest) throws -> Data {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as? [String: Any])
        json["schemaVersion"] = 1
        json["draft"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest.draft))
        json.removeValue(forKey: "documents")
        json.removeValue(forKey: "activeDocumentID")
        var jobs = try #require(json["jobs"] as? [[String: Any]])
        for index in jobs.indices { jobs[index].removeValue(forKey: "documentID") }
        json["jobs"] = jobs
        var assets = try #require(json["assets"] as? [[String: Any]])
        for index in assets.indices {
            for key in ["name", "isFavorite", "note"] { assets[index].removeValue(forKey: key) }
        }
        json["assets"] = assets
        return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    }
}
