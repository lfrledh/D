import DInference
import Darwin
import Foundation
import Testing
@testable import DWorkbench

@Suite("Durable project migration")
struct ProjectMigrationTests {
    private enum Interrupted: Error { case afterBoundary }

    // Frozen single-document, text-sources and instance-aware formats. Do not
    // generate these with the current encoder: omissions and whitespace matter.
    private static let v1 = Data(#"""
    {"schemaVersion":1,"name":"Single","id":"11111111-1111-4111-8111-111111111111",
     "createdAt":1,"updatedAt":2,"assets":[],"jobs":[],
     "draft":{"prompt":"unsaved","randomSeed":false,"seedText":"-"}}
    """#.utf8)
    private static let v20 = Data(#"""
    {"schemaVersion":20,"revision":7,"name":"Local","createdAt":1,"updatedAt":2,
     "id":"22222222-2222-4222-8222-222222222222","instanceID":"33333333-3333-4333-8333-333333333333",
     "assets":[],"jobs":[],"pendingAudioCaptures":[],
     "activeDocumentID":"44444444-4444-4444-8444-444444444444",
     "documents":[{"id":"44444444-4444-4444-8444-444444444444","kind":"image","name":"First",
       "draft":{"prompt":"keep","randomSeed":true,"seedText":"0",
         "imageSettings":{"executionProfile":{"identifier":"verified512","revision":1},"height":512,"width":512}}}]}
    """#.utf8)
    private static let chat = Data(#"""
    {"version":1,"revision":9,"presets":[],"selectedSessionID":"55555555-5555-4555-8555-555555555555",
     "sessions":[{"id":"55555555-5555-4555-8555-555555555555","title":"旧会话","archived":false,
       "draft":"e\u0301\n未提交 / 👩‍💻","attachments":[],"systemPrompt":"keep","attempts":[],
       "selectedLeafID":"66666666-6666-4666-8666-666666666666",
       "messages":[{"id":"66666666-6666-4666-8666-666666666666","role":"user","text":"你好","attachments":[]}]}]}
    """#.utf8)

    private static func install(_ manifest: Data, chat: Data?, at root: URL) throws {
        for name in ["Tasks", "Audio"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try manifest.write(to: root.appendingPathComponent("project.json"), options: .withoutOverwriting)
        try chat?.write(to: root.appendingPathComponent("quick-chat.json"), options: .withoutOverwriting)
    }

    @Test(arguments: [1, 10, 20], ProjectMigrationCheckpoint.allCases)
    func interruptedUpgradePreservesBothOriginals(version: Int, stop: ProjectMigrationCheckpoint) async throws {
        try await withFixture { fixture in
            let original = version == 1 ? Self.v1 : (version == 10 ? TextSourcesLegacyFixture.project : Self.v20)
            let legacy = try JSONDecoder().decode(ProjectManifest.self, from: original)
            let state = try JSONDecoder().decode(ChatState.self, from: Self.chat)
            let root = fixture.project
            try Self.install(original, chat: Self.chat, at: root)
            let file = root.appendingPathComponent("project.json")
            let live = root.appendingPathComponent("quick-chat.json")
            let backup = root.appendingPathComponent("project.v\(version).backup.json")
            let chatBackup = root.appendingPathComponent("quick-chat.v\(version).backup.json")
            var info = stat()
            try #require(lstat(live.path, &info) == 0)
            let liveIdentity = AssetFileFingerprint(info)
            await #expect(throws: Interrupted.self) {
                _ = try await ProjectStore.open(at: root, migrationCheckpoint: { point in
                    if point == stop { throw Interrupted.afterBoundary }
                })
            }
            let interrupted = try Data(contentsOf: file)
            if stop == .publicationDurable {
                #expect(try JSONDecoder().decode(ProjectManifest.self, from: interrupted).schemaVersion == 21)
            } else {
                #expect(interrupted == original)
            }
            #expect(try Data(contentsOf: backup) == original)
            #expect(try Data(contentsOf: live) == Self.chat)
            if stop == .backupDurable || stop == .chatBackupStaged {
                #expect(!FileManager.default.fileExists(atPath: chatBackup.path))
            } else {
                #expect(try Data(contentsOf: chatBackup) == Self.chat)
            }

            let migrated = try await ProjectStore.open(at: root)
            let current = await migrated.snapshot()
            #expect(current.schemaVersion == 21 && current.revision == legacy.revision + 1)
            #expect(current.id == legacy.id && current.instanceID == legacy.instanceID)
            #expect(current.documents == legacy.documents && current.activeDocumentID == legacy.activeDocumentID)
            #expect(try await migrated.chatState() == state)
            try await migrated.close()
            let committed = try Data(contentsOf: file)
            if stop == .publicationDurable { #expect(committed == interrupted) }
            let reopened = try await ProjectStore.open(at: root, migrationCheckpoint: { _ in throw Interrupted.afterBoundary })
            #expect(await reopened.snapshot() == current)
            #expect(try await reopened.chatState() == state)
            try await reopened.close()
            #expect(try Data(contentsOf: file) == committed)
            #expect(try Data(contentsOf: backup) == original)
            #expect(try Data(contentsOf: chatBackup) == Self.chat)
            #expect(try Data(contentsOf: live) == Self.chat)
            try #require(lstat(live.path, &info) == 0)
            #expect(AssetFileFingerprint(info) == liveIdentity)
        }
    }

    @Test(arguments: Array(2...12) + Array(16...20))
    func everyMultiDocumentVersionWithoutChatUpgradesDirectly(version: Int) async throws {
        try await withFixture { fixture in
            let manifest = ProjectManifest(schemaVersion: version, revision: 4, name: "No chat")
            let bytes = try JSONEncoder().encode(manifest)
            try Self.install(bytes, chat: nil, at: fixture.project)
            let store = try await ProjectStore.open(at: fixture.project)
            let result = await store.snapshot()
            #expect(result.schemaVersion == 21 && result.revision == 5)
            try await store.close()
            let files = try FileManager.default.contentsOfDirectory(atPath: fixture.project.path)
            #expect(files.filter { $0.hasSuffix(".backup.json") } == ["project.v\(version).backup.json"])
            #expect(!files.contains("quick-chat.json"))
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent("project.v\(version).backup.json")) == bytes)
        }
    }

    @Test(arguments: [13, 14, 15, 22])
    func unsupportedHeadersFailBeforeReadingPayloadOrBackingUp(version: Int) async throws {
        try await withFixture { fixture in
            let bytes = Data("{\"schemaVersion\":\(version)}".utf8)
            try Self.install(bytes, chat: Self.chat, at: fixture.project)
            await #expect(throws: ProjectStoreError.unsupportedSchema(version)) {
                _ = try await ProjectStore.open(at: fixture.project)
            }
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent("project.json")) == bytes)
            let names = try FileManager.default.contentsOfDirectory(atPath: fixture.project.path)
            #expect(!names.contains { $0.hasSuffix(".backup.json") })
        }
    }

    @Test(arguments: ["truncated", "invalid", "unknown", "symlink", "hardlink"])
    func unreadableLegacyChatPreservesBytesWithoutBlockingMigration(kind: String) async throws {
        try await withFixture { fixture in
            let root = fixture.project
            try Self.install(Self.v20, chat: nil, at: root)
            let live = root.appendingPathComponent("quick-chat.json")
            let outside = fixture.directory.appendingPathComponent("other")
            try Self.chat.write(to: outside)
            switch kind {
            case "symlink": try FileManager.default.createSymbolicLink(at: live, withDestinationURL: outside)
            case "hardlink": try FileManager.default.linkItem(at: outside, to: live)
            case "truncated": try Self.chat.dropLast().write(to: live)
            default:
                var object = try #require(JSONSerialization.jsonObject(with: Self.chat) as? [String: Any])
                object[kind == "invalid" ? "version" : "futureField"] = 999
                try JSONSerialization.data(withJSONObject: object).write(to: live)
            }
            let before = try Data(contentsOf: live)
            let store = try await ProjectStore.open(at: root)
            #expect(try Data(contentsOf: live) == before)
            #expect(try Data(contentsOf: outside) == Self.chat)
            #expect(try Data(contentsOf: root.appendingPathComponent("project.v20.backup.json")) == Self.v20)
            #expect(await store.snapshot().schemaVersion == ProjectManifest.currentSchemaVersion)
            let backup = root.appendingPathComponent("quick-chat.v20.backup.json")
            if kind == "symlink" || kind == "hardlink" {
                #expect(!FileManager.default.fileExists(atPath: backup.path))
            } else {
                #expect(try Data(contentsOf: backup) == before)
            }
            await #expect(throws: (any Error).self) { _ = try await store.chatState() }
            let name = try await store.restartUnreadableChat()
            #expect(try Data(contentsOf: root.appendingPathComponent(name)) == before)
            #expect(try Data(contentsOf: outside) == Self.chat)
            #expect(try await store.chatState().sessions.isEmpty)
            await #expect(throws: (any Error).self) { _ = try await store.restartUnreadableChat() }
        }
    }

    @Test func externalFixPreventsRestartOfDamagedChat() async throws {
        try await withFixture { fixture in
            let root = fixture.project
            try Self.install(Self.v20, chat: Data("broken".utf8), at: root)
            let store = try await ProjectStore.open(at: root)
            await #expect(throws: (any Error).self) { _ = try await store.chatState() }
            let url = root.appendingPathComponent("quick-chat.json")
            try Self.chat.write(to: url, options: .atomic)
            await #expect(throws: (any Error).self) { _ = try await store.restartUnreadableChat() }
            #expect(try Data(contentsOf: url) == Self.chat)
        }
    }

    @Test(arguments: ["collision", "symlink", "publishRace", "backupEdit", "sameBytes", "appeared", "lock", "moved"])
    func firstOpenRechecksSourcesAndNeverReplacesForeignFiles(kind: String) async throws {
        try await withFixture { fixture in
            let root = fixture.project
            try Self.install(Self.v20, chat: kind == "appeared" ? nil : Self.chat, at: root)
            let live = root.appendingPathComponent("quick-chat.json")
            let backup = root.appendingPathComponent("quick-chat.v20.backup.json")
            let moved = fixture.directory.appendingPathComponent("Moved.dproject")
            let other = fixture.directory.appendingPathComponent("foreign")
            let sentinel = Data("unrelated".utf8)
            try sentinel.write(to: other)
            if kind == "collision" { try sentinel.write(to: backup) }
            if kind == "symlink" { try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: other) }
            await #expect(throws: ProjectStoreError.self) {
                _ = try await ProjectStore.open(at: root, migrationCheckpoint: { point in
                    if point == .chatBackupStaged, kind == "publishRace" {
                        try sentinel.write(to: backup, options: .withoutOverwriting)
                    }
                    guard point == .manifestStaged else { return }
                    switch kind {
                    case "backupEdit": try sentinel.write(to: backup, options: .atomic)
                    case "sameBytes", "appeared": try Self.chat.write(to: live, options: .atomic)
                    case "lock": try sentinel.write(to: root.appendingPathComponent(".project.lock"), options: .atomic)
                    case "moved": try FileManager.default.moveItem(at: root, to: moved)
                    default: break
                    }
                })
            }
            let actual = kind == "moved" ? moved : root
            #expect(try Data(contentsOf: actual.appendingPathComponent("project.json")) == Self.v20)
            #expect(try Data(contentsOf: actual.appendingPathComponent("quick-chat.json")) == Self.chat)
            #expect(try Data(contentsOf: other) == sentinel)
            if ["collision", "symlink", "publishRace", "backupEdit"].contains(kind) {
                #expect(try Data(contentsOf: backup) == sentinel)
            }
        }
    }

    @Test(arguments: [ProjectMigrationCheckpoint.chatBackupStaged, .manifestStaged])
    func inPlaceEditOfHiddenStagingFileCannotBePublished(stop: ProjectMigrationCheckpoint) async throws {
        try await withFixture { fixture in
            let root = fixture.project
            try Self.install(Self.v20, chat: Self.chat, at: root)
            await #expect(throws: ProjectStoreError.externalModification) {
                _ = try await ProjectStore.open(at: root, migrationCheckpoint: { point in
                    guard point == stop else { return }
                    let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
                    let partial = try #require(names.first { $0.hasPrefix(".d-") && $0.hasSuffix(".partial") })
                    let handle = try FileHandle(forWritingTo: root.appendingPathComponent(partial))
                    try handle.truncate(atOffset: 1)
                    try handle.close()
                })
            }
            #expect(try Data(contentsOf: root.appendingPathComponent("project.json")) == Self.v20)
            #expect(try Data(contentsOf: root.appendingPathComponent("quick-chat.json")) == Self.chat)
            let retry = try await ProjectStore.open(at: root)
            #expect(await retry.snapshot().schemaVersion == 21)
            try await retry.close()
            #expect(try Data(contentsOf: root.appendingPathComponent("quick-chat.v20.backup.json")) == Self.chat)
        }
    }

    @Test(arguments: [false, true])
    func chatChangedOrRemovedAfterBackupsCannotBeAdoptedOnRetry(removed: Bool) async throws {
        try await withFixture { fixture in
            let root = fixture.project
            try Self.install(Self.v20, chat: Self.chat, at: root)
            let live = root.appendingPathComponent("quick-chat.json")
            let edit = Self.chat + Data("\n".utf8)
            await #expect(throws: ProjectStoreError.externalModification) {
                _ = try await ProjectStore.open(at: root, migrationCheckpoint: { point in
                    guard point == .beforePublication else { return }
                    if removed { try FileManager.default.removeItem(at: live) }
                    else { try edit.write(to: live, options: .atomic) }
                })
            }
            await #expect(throws: ProjectStoreError.self) { _ = try await ProjectStore.open(at: root) }
            #expect(try Data(contentsOf: root.appendingPathComponent("project.json")) == Self.v20)
            #expect(try Data(contentsOf: root.appendingPathComponent("project.v20.backup.json")) == Self.v20)
            #expect(try Data(contentsOf: root.appendingPathComponent("quick-chat.v20.backup.json")) == Self.chat)
            if removed { #expect(!FileManager.default.fileExists(atPath: live.path)) }
            else { #expect(try Data(contentsOf: live) == edit) }
        }
    }

    @Test func restoreVersionTwentyUpgradesInsideIndependentCopy() async throws {
        try await withFixture { fixture in
            let legacy = try JSONDecoder().decode(ProjectManifest.self, from: Self.v20)
            func input(_ path: String, _ data: Data) -> ProjectBackupInput {
                .init(relativePath: path, sourceURL: nil, data: data, sha256: AssetLocationFiles.hash(data),
                      byteCount: UInt64(data.count))
            }
            let plan = ProjectBackupPlan(projectID: legacy.id, revision: legacy.revision,
                                         files: [input("project.json", Self.v20), input("quick-chat.json", Self.chat)])
            let archive = fixture.directory.appendingPathComponent("Old.dbackup")
            _ = try await ProjectBackup.create(plan, at: archive)
            _ = try await ProjectStore.restoreBackup(at: archive, to: fixture.project)
            let store = try await ProjectStore.open(at: fixture.project, migrationCheckpoint: { _ in throw Interrupted.afterBoundary })
            let current = await store.snapshot()
            #expect(current.schemaVersion == 21 && current.revision == legacy.revision + 1)
            #expect(current.id == legacy.id && current.effectiveInstanceID != legacy.effectiveInstanceID)
            #expect(current.documents == legacy.documents)
            let expected = try JSONDecoder().decode(ChatState.self, from: Self.chat)
            #expect(try await store.chatState() == expected)
            try await store.close()
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent("project.v20.backup.json")) == Self.v20)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent("quick-chat.v20.backup.json")) == Self.chat)
            #expect(try Data(contentsOf: fixture.project.appendingPathComponent("quick-chat.json")) == Self.chat)
            _ = try await ProjectBackup.verify(at: archive)
        }
    }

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
