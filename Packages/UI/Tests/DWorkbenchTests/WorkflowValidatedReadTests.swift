import CryptoKit
import Foundation
import Testing
@testable import DWorkbench

@Suite("Validated workflow reads")
struct WorkflowValidatedReadTests {
    private func fixture() async throws -> (ProjectStore, WorkflowArchive) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("validated-read-\(UUID()).dproject")
        let store = try await ProjectStore.create(at: root, name: "读取保护")
        var input = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("中文 e\u{301} 👩🏽‍🎨"))
        let revision = try #require(try await store.workflowState().archive).revision
        let archive = try await store.saveWorkflow(graphs: [.init(nodes: [input])], runs: [], expectedRevision: revision)
        #expect(try await store.workflowState().archive == archive)
        #expect(try await store.workflowState().archive == archive)
        return (store, archive)
    }

    // Substitute a same-length payload after the durable write. The old manifest
    // must still open, and a retry must not claim the unreferenced foreign leaf.
    @Test func r5ReplacedAssetCannotPublish() async throws {
        let (store, prior) = try await fixture()
        let id = UUID()
        let file = store.rootURL.appendingPathComponent("WorkflowAssets/\(id.uuidString)/content.txt")
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.publishWorkflowAsset(data: Data("original".utf8), mediaType: "text/plain",
                metadata: .init(), name: "QA", parents: [], operationID: "d.text.input", stepID: nil,
                request: nil, details: [:], assetID: id, checkpoint: { checkpoint in
                    if case .assetDurable = checkpoint {
                        try Data("replaced".utf8).write(to: file, options: .atomic)
                    }
                })
        }
        #expect(try Data(contentsOf: file) == Data("replaced".utf8))
        #expect(try await store.workflowState().archive == prior)
        try await store.close()
    }

    @Test func r5SnapshotDurableChangedBytesCannotPublishPointer() async throws {
        let (store, saved) = try await fixture()
        let root = store.rootURL
        let directory = root.appendingPathComponent("Workflows")
        let file = root.appendingPathComponent(ProjectStore.manifestFilename)
        let manifest = try Data(contentsOf: file)
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        let id = UUID(), data = Data("retry".utf8)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.publishWorkflowAsset(data: data, mediaType: "text/plain", metadata: .init(),
                name: "Source", parents: [], operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: id,
                checkpoint: { point in
                    guard case .snapshotDurable = point else { return }
                    let added = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)).subtracting(before)
                    try #require(added.count == 1)
                    let path = directory.appendingPathComponent(try #require(added.first))
                    var bytes = try Data(contentsOf: path)
                    bytes[0] ^= 1
                    try bytes.write(to: path)
                })
        }
        #expect(try Data(contentsOf: file) == manifest)
        let added = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)).subtracting(before)
        let foreign = directory.appendingPathComponent(try #require(added.first))
        let changed = try Data(contentsOf: foreign)
        try await store.close()
        let reopened = try await ProjectStore.open(at: root)
        #expect(try await reopened.workflowState().archive == saved)
        let asset = try await reopened.publishWorkflowAsset(data: data, mediaType: "text/plain",
            name: "Source", operationID: "d.text.input", assetID: id)
        #expect(try await reopened.workflowData(asset.record.reference) == data)
        #expect(try Data(contentsOf: foreign) == changed)
        try await reopened.close()
    }

    @Test func r5SameBytesReplacementSurvivesRealRetirement() async throws {
        let (store, _) = try await fixture()
        let root = store.rootURL
        let directory = root.appendingPathComponent("Workflows")
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        _ = try await store.publishWorkflowAsset(data: Data("sample".utf8), mediaType: "text/plain", metadata: .init(),
            name: "Source", parents: [], operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: UUID(),
            checkpoint: { point in
                guard case .snapshotDurable = point else { return }
                let added = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)).subtracting(before)
                try #require(added.count == 1)
                let path = directory.appendingPathComponent(try #require(added.first))
                try Data(contentsOf: path).write(to: path, options: .atomic)
            })
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        let replaced = root.appendingPathComponent(pointer.relativePath)
        let bytes = try Data(contentsOf: replaced)
        var current = try #require(try await store.workflowState().archive)
        for name in ["seed", "eligible", "previous", "current"] {
            current.graphs[0].name = name
            current = try await store.saveWorkflow(graphs: current.graphs, runs: [], expectedRevision: current.revision)
        }
        let target = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dbackup")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: target))
        #expect(ticket.count == 1)
        #expect(try await store.retireArchivedSnapshots(ticket) == 1)
        #expect(try Data(contentsOf: replaced) == bytes)
        #expect(try await store.workflowState().archive == current)
        try await store.close()
    }

    @Test func r5NewGenerationWriteAndHistoryStagingPermissionInterruptions() async throws {
        let (store, saved) = try await fixture()
        let root = store.rootURL
        let folder = root.appendingPathComponent("Workflows")
        let manifest = root.appendingPathComponent(ProjectStore.manifestFilename)
        let original = try Data(contentsOf: manifest)
        let id = UUID(), data = Data("retry".utf8)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        await #expect(throws: ProjectStoreError.self) {
            _ = try await store.publishWorkflowAsset(data: data, mediaType: "text/plain", metadata: .init(),
                name: "Source", parents: [], operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: id,
                checkpoint: { point in
                    guard case .assetDurable = point else { return }
                    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
                })
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try Data(contentsOf: manifest) == original)
        #expect(try await store.workflowState().archive == saved)
        let asset = try await store.publishWorkflowAsset(data: data, mediaType: "text/plain",
            name: "Source", operationID: "d.text.input", assetID: id)
        let first = try #require(await store.snapshot().workflowSnapshot)
        let path = root.appendingPathComponent(first.relativePath)
        let bytes = try Data(contentsOf: path)
        var current = try #require(try await store.workflowState().archive)
        for name in ["previous", "current"] {
            current.graphs[0].name = name
            current = try await store.saveWorkflow(graphs: current.graphs, runs: [], expectedRevision: current.revision)
        }
        let target = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dbackup")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: target))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await #expect(throws: ProjectStoreError.self) { _ = try await store.retireArchivedSnapshots(ticket) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try Data(contentsOf: path) == bytes)
        #expect(try await store.retireArchivedSnapshots(ticket) == 1)
        try await store.close()
        let reopened = try await ProjectStore.open(at: root)
        #expect(try await reopened.workflowState().archive == current)
        #expect(try await reopened.workflowData(asset.record.reference) == data)
        try await reopened.close()
    }

    @Test func r5DirectorySyncInterruptionKeepsPublishedGeneration() async throws {
        let (store, _) = try await fixture()
        let file = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let old = try Data(contentsOf: file)
        let id = UUID(), data = Data("published".utf8)
        await #expect(throws: POSIXError.self) {
            _ = try await store.publishWorkflowAsset(data: data, mediaType: "text/plain", metadata: .init(),
                name: "Source", parents: [], operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: id,
                checkpoint: { if case .manifestPublished = $0 { throw POSIXError(.EIO) } })
        }
        let published = try Data(contentsOf: file)
        #expect(published != old)
        try await store.flush()
        let asset = try await store.publishWorkflowAsset(data: data, mediaType: "text/plain",
            name: "Source", operationID: "d.text.input", assetID: id)
        #expect(try Data(contentsOf: file) == published)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowData(asset.record.reference) == data)
        #expect(await reopened.snapshot().assets.count == 1)
        try await reopened.close()
    }

    @Test func r5ReadOnlyV19UnknownOperationPreservesGraphAndExportsWork() async throws {
        let (store, _) = try await fixture()
        let root = store.rootURL, parent = root.deletingLastPathComponent()
        let data = Data("recoverable work".utf8)
        let asset = try await store.publishWorkflowAsset(data: data, mediaType: "text/plain",
            name: "Source", operationID: "d.text.input")
        var archive = try #require(try await store.workflowState().archive)
        var manifest = await store.snapshot()
        try await store.close()
        archive.graphs[0].nodes[0].operationID = "future.unknown"
        let bytes = try ProjectStore.workflowBytes(archive)
        let pointer = try #require(manifest.workflowSnapshot)
        let path = root.appendingPathComponent(pointer.relativePath)
        try bytes.write(to: path)
        manifest.schemaVersion = 19
        manifest.workflowSnapshot = .init(generation: pointer.generation, byteCount: bytes.count,
            sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let legacy = try JSONEncoder().encode(manifest)
        let file = root.appendingPathComponent(ProjectStore.manifestFilename)
        try legacy.write(to: file)
        let lock = root.appendingPathComponent(".project.lock")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: lock.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path) }
        await #expect(throws: ProjectStoreError.self) { _ = try await ProjectStore.open(at: root) }
        let copy = parent.appendingPathComponent(UUID().uuidString + ".dproject")
        try await ProjectBackup.copyReadOnlyProject(at: root, to: copy)
        let opened = try await ProjectStore.open(at: copy)
        let state = try await opened.workflowState()
        #expect(state.archive == nil && state.readOnlyCode == "workflow.readOnly.operation")
        #expect(state.originalBytes == bytes)
        let revision = archive.revision
        await #expect(throws: DIssue.self) {
            _ = try await opened.saveWorkflow(graphs: [], runs: [], expectedRevision: revision)
        }
        let content = try await opened.readOnlyAsset(id: asset.asset.id)
        let exported = parent.appendingPathComponent(UUID().uuidString + ".txt")
        try await opened.exportReadOnlyCopy(content.token, to: exported)
        #expect(try Data(contentsOf: exported) == data)
        try await opened.close()
        #expect(try Data(contentsOf: file) == legacy)
        #expect(try Data(contentsOf: path) == bytes)
        #expect(try Data(contentsOf: copy.appendingPathComponent(pointer.relativePath)) == bytes)
    }

    @Test func exactWorkflowBytesAndCapacityRecovery() async throws {
        let (store, base) = try await fixture()
        var candidate = base
        let limit = 32 * 1024 * 1024
        candidate.graphs[0].name = "/"
        let length = try ProjectStore.workflowBytes(candidate).count
        candidate.graphs[0].name += String(repeating: "a", count: limit - length - 1)
        let below = try await store.saveWorkflow(graphs: candidate.graphs, runs: [], expectedRevision: base.revision)
        #expect(await store.snapshot().workflowSnapshot?.byteCount == limit - 1)
        candidate.graphs[0].name.append("x")
        let full = try await store.saveWorkflow(graphs: candidate.graphs, runs: [], expectedRevision: below.revision)
        #expect(await store.snapshot().workflowSnapshot?.byteCount == limit)
        candidate.graphs[0].name.append("y")
        await #expect(throws: DIssue.self) {
            _ = try await store.saveWorkflow(graphs: candidate.graphs, runs: [], expectedRevision: full.revision)
        }
        #expect(try await store.workflowState().archive?.revision == full.revision)
        let reduced = try await store.saveWorkflow(graphs: base.graphs, runs: [], expectedRevision: full.revision)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive == reduced)
        try await reopened.close()
    }

    @Test func archivedNodeCountIncludesRecordedGraphs() throws {
        let op = try #require(WorkflowRegistry.standard.operation("d.text.input"))
        let block = (0..<256).map { _ in op.definition.makeNode() }
        var archive = WorkflowArchive(graphs: (0..<256).map { _ in WorkflowGraph(nodes: block) })
        let last = archive.graphs[255].nodes.removeLast()
        try ProjectStore.validateWorkflowLimits(archive) // 65535
        archive.graphs[255].nodes.append(last)
        try ProjectStore.validateWorkflowLimits(archive) // 65536
        archive.runs = [.init(graph: .init(nodes: [last]), targetNodeID: last.id, status: .completed)]
        do {
            try ProjectStore.validateWorkflowLimits(archive)
            Issue.record("Accepted 65537 stored nodes")
        } catch let issue as DIssue {
            #expect(issue.code == "workflow.issue.storedWorkflowNodeBudget")
        }
    }

    @Test func interruptedMigrationPreservesOriginalAndCapturedBackupAfterRetirement() async throws {
        let (seed, initial) = try await fixture()
        let root = seed.rootURL
        var manifest = await seed.snapshot()
        let original = root.appendingPathComponent(try #require(manifest.workflowSnapshot).relativePath)
        let originalBytes = try Data(contentsOf: original)
        try await seed.close()
        manifest.schemaVersion = 16
        let legacy = try JSONEncoder().encode(manifest)
        let file = root.appendingPathComponent(ProjectStore.manifestFilename)
        try legacy.write(to: file)
        struct Interrupted: Error {}
        await #expect(throws: Interrupted.self) {
            _ = try await ProjectStore.open(at: root, migrationCheckpoint: { point in
                if point == .backupDurable { throw Interrupted() }
            })
        }
        #expect(try Data(contentsOf: file) == legacy)
        let store = try await ProjectStore.open(at: root)
        var current = initial
        func save(_ name: String) async throws -> URL {
            current.graphs[0].name = name
            current = try await store.saveWorkflow(graphs: current.graphs, runs: [], expectedRevision: current.revision)
            let pointer = try #require(await store.snapshot().workflowSnapshot)
            return root.appendingPathComponent(pointer.relativePath)
        }
        let first = try await save("one")
        let plan = try await store.backupPlan()
        let second = try await save("two")
        let third = try await save("three")
        #expect(FileManager.default.fileExists(atPath: first.path))
        let verified = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dbackup")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: verified))
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(try await store.retireArchivedSnapshots(ticket) == 1)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        for retained in [second, third] { #expect(FileManager.default.fileExists(atPath: retained.path)) }
        #expect(try Data(contentsOf: original) == originalBytes)
        #expect(try Data(contentsOf: root.appendingPathComponent("project.v16.backup.json")) == legacy)
        let backup = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dbackup")
        let destination = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dproject")
        _ = try await ProjectBackup.create(plan, at: backup)
        _ = try await ProjectBackup.verify(at: backup)
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination)
        #expect(try await restored.workflowState().archive?.graphs.first?.name == "one")
        #expect(try await store.workflowState().archive?.graphs.first?.name == "three")
        try await restored.close()
        try await store.close()
    }

    @Test func historyHundredChangesAndTwentyColdReads() async throws {
        let (store, initial) = try await fixture()
        let root = store.rootURL
        func size(_ url: URL) throws -> Int64 {
            let list = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey,.fileSizeKey]))
            var total: Int64 = 0
            for case let child as URL in list {
                let values = try child.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey])
                if values.isRegularFile == true { total += Int64(try #require(values.fileSize)) }
            }
            return total
        }
        func available() throws -> Int64 {
            let values = try FileManager.default.attributesOfFileSystem(forPath: root.path)
            return try #require(values[.systemFreeSize] as? NSNumber).int64Value
        }
        let start = try size(root), startFree = try available()
        var archive = initial
        for i in 1...100 {
            archive.graphs[0].name = "history-" + String(i)
            archive = try await store.saveWorkflow(graphs: archive.graphs, runs: [], expectedRevision: archive.revision)
        }
        let peak = try size(root)
        let destination = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dbackup")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: destination))
        #expect(ticket.count == 98)
        #expect(try await store.retireArchivedSnapshots(ticket) == 98)
        let after = try size(root)
        try await store.close()
        for _ in 0..<20 {
            let current = try await ProjectStore.open(at: root)
            #expect(try await current.workflowState().archive == archive)
            try await current.close()
        }
        let end = try size(root)
        #expect(end == after)
        let saved = try size(destination), finalFree = try available()
        print("R3_HISTORY bytes start=\(start) after100=\(peak) afterArchive=\(after) after20=\(end) backup=\(saved) freeStart=\(startFree) freeEnd=\(finalFree)")
    }

    @Test func onlyRetireOwnVerifiedSupersededSnapshots() async throws {
        let (initial, archive) = try await fixture()
        let root = initial.rootURL
        let inherited = try #require(await initial.snapshot().workflowSnapshot)
        try await initial.close()
        let store = try await ProjectStore.open(at: root)
        let unknown = root.appendingPathComponent("Workflows/" + UUID().uuidString + ".json")
        try Data("external".utf8).write(to: unknown)
        var current = archive
        var urls: [URL] = []
        for i in 0...4 {
            current.graphs[0].name = "edit-" + String(i)
            current = try await store.saveWorkflow(graphs: current.graphs, runs: [], expectedRevision: current.revision)
            let pointer = try #require(await store.snapshot().workflowSnapshot)
            urls.append(root.appendingPathComponent(pointer.relativePath))
            if i == 1 { try Data("external edit".utf8).write(to: urls[0]) }
            _ = try await store.saveWorkflow(graphs: current.graphs, runs: [], expectedRevision: current.revision)
            #expect(await store.snapshot().workflowSnapshot == pointer)
        }
        #expect(try Data(contentsOf: unknown) == Data("external".utf8))
        #expect(try Data(contentsOf: urls[0]) == Data("external edit".utf8))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(inherited.relativePath).path))
        #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        let verified = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dbackup")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: verified))
        #expect(ticket.count == 2)
        #expect(try await store.retireArchivedSnapshots(ticket) == 2)
        #expect(urls.map { FileManager.default.fileExists(atPath: $0.path) } == [true, false, false, true, true])
        #expect(try await store.workflowState().archive == current)
        try await store.close()
    }

    @Test func formerlyVerifiedArchiveCannotBeSwappedForAnotherDirectory() async throws {
        let (store, _) = try await fixture()
        let plan = try await store.backupPlan()
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        let base = store.rootURL.deletingLastPathComponent()
        let path = base.appendingPathComponent(UUID().uuidString + ".dbackup")
        let receipt = try await ProjectBackup.create(plan, at: path)
        let seal = try await ProjectBackup.verifyRecovery(at: path, id: receipt.id, plan: plan)
        try ProjectBackup.requireArchived(pointer, at: path, seal: seal)
        try FileManager.default.moveItem(at: path, to: base.appendingPathComponent(UUID().uuidString + ".dbackup"))
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try ProjectBackup.requireArchived(pointer, at: path, seal: seal) }
        #expect(try await store.workflowState().archive != nil)
        try await store.close()
    }

    @Test func historyRetirementRequiresIntactArchiveAndSameOwner() async throws {
        let (store, original) = try await fixture()
        var current = original
        let root = store.rootURL
        var first: URL?
        for name in ["a", "b", "c"] {
            current.graphs[0].name = name
            current = try await store.saveWorkflow(graphs: current.graphs, runs: [], expectedRevision: current.revision)
            let pointer = try #require(await store.snapshot().workflowSnapshot)
            if first == nil { first = root.appendingPathComponent(pointer.relativePath) }
        }
        let file = try #require(first)
        let bytes = try Data(contentsOf: file)
        let parent = root.deletingLastPathComponent()
        let target = parent.appendingPathComponent(UUID().uuidString + ".dbackup")
        let ticket = try #require(try await store.archiveEarlierSnapshots(at: target))
        #expect(ticket.count == 1)
        let contents = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil)?.allObjects as? [URL]
        let copy = try #require(contents?.first { $0.lastPathComponent == file.lastPathComponent })
        try Data("changed".utf8).write(to: copy, options: .atomic)
        await #expect(throws: (any Error).self) { _ = try await store.retireArchivedSnapshots(ticket) }
        #expect(try Data(contentsOf: file) == bytes)
        let next = parent.appendingPathComponent(UUID().uuidString + ".dbackup")
        let second = try #require(try await store.archiveEarlierSnapshots(at: next))
        try await store.close()
        let reopened = try await ProjectStore.open(at: root)
        await #expect(throws: ProjectStoreError.self) { _ = try await reopened.retireArchivedSnapshots(second) }
        #expect(try Data(contentsOf: file) == bytes)
        try await reopened.close()
    }

    @Test func sameBytesReplacementDoesNotGrantOwnership() async throws {
        let (store, _) = try await fixture()
        let directory = store.rootURL.appendingPathComponent("Workflows")
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        _ = try await store.publishWorkflowAsset(data: Data("owned".utf8), mediaType: "text/plain", metadata: .init(),
            name: "Source", parents: [], operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: UUID(),
            checkpoint: { point in
                if case .snapshotDurable = point {
                    let additions = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)).subtracting(before)
                    let path = directory.appendingPathComponent(try #require(additions.first))
                    try Data(contentsOf: path).write(to: path, options: .atomic)
                }
            })
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        let path = store.rootURL.appendingPathComponent(pointer.relativePath)
        let bytes = try Data(contentsOf: path)
        let read = try AssetLocationFiles.read(path, maximum: 1024 * 1024)
        #expect(throws: ProjectStoreError.self) { try AssetLocationFiles.register(path, read: read, role: .externalOriginal) }
        for index in 0..<3 {
            var archive = try #require(try await store.workflowState().archive)
            archive.graphs[0].name = "Update " + String(index)
            _ = try await store.saveWorkflow(graphs: archive.graphs, runs: [], expectedRevision: archive.revision)
        }
        #expect(try Data(contentsOf: path) == bytes)
        try await store.close()
    }

    @Test func immediatePostSaveCacheStillRejectsChangedSnapshotBeforeWarmRead() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("validated-immediate-\(UUID()).dproject")
        let store = try await ProjectStore.create(at: root, name: "立即读取保护")
        let revision = try #require(try await store.workflowState().archive).revision
        var input = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        input.dataConfiguration = .init(value: .text("提交后 e\u{301} 👩🏽‍🎨"))
        let saved = try await store.saveWorkflow(graphs: [.init(nodes: [input])], runs: [], expectedRevision: revision)

        // Do not warm workflowState after save. The Store now owns a post-commit validation cache.
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        let snapshot = store.rootURL.appendingPathComponent(pointer.relativePath)
        let manifest = store.rootURL.appendingPathComponent("project.json")
        let manifestBytes = try Data(contentsOf: manifest)
        var altered = try Data(contentsOf: snapshot)
        altered[altered.startIndex] = altered[altered.startIndex] == 123 ? 91 : 123
        try altered.write(to: snapshot)

        await #expect(throws: (any Error).self) { _ = try await store.workflowState() }
        await #expect(throws: (any Error).self) {
            _ = try await store.saveWorkflow(
                graphs: saved.graphs, runs: saved.runs, expectedRevision: saved.revision, tools: saved.tools
            )
        }
        #expect(try Data(contentsOf: manifest) == manifestBytes)
        #expect(try Data(contentsOf: snapshot) == altered)
        try await store.close()
    }

    @Test @MainActor func postCommitCachePreservesExactUnicodeOptionalRecordAndNestedControl() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("validated-unicode-\(UUID()).dproject")
        let store = try await ProjectStore.create(at: root, name: "精确往返")
        let exact = "中文 e\u{301} 👩🏽‍🎨 \u{1F1EF}\u{1F1F5}"
        let outerTitle = "外层：\(exact)"
        let leafFieldName = "叶值 e\u{301}"
        let fields: [WorkflowRecordField] = [
            .init(leafFieldName, .text),
            .init("可选 e\u{301}", .optional(.text), required: false),
        ]
        let value = WorkflowDatum.record(schema: fields, fields: [
            leafFieldName: .text(exact),
            "可选 e\u{301}": .none(.text),
        ])
        func input(_ title: String) throws -> WorkflowNode {
            var node = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
            node.title = title
            node.dataConfiguration = .init(value: value)
            return node
        }
        func branch(_ title: String, then yes: WorkflowGraph, otherwise no: WorkflowGraph) throws -> WorkflowNode {
            var node = try #require(WorkflowRegistry.standard.operation("d.control.branch")).definition.makeNode()
            node.title = title
            node.control = .branch(predicate: .init(comparison: .exists), then: yes, otherwise: no)
            return node
        }

        let deepest = WorkflowGraph(name: exact, nodes: [try input("叶：\(exact)")])
        let fallback = WorkflowGraph(name: "保留组合字符 e\u{301}", nodes: [try input("否：\(exact)")])
        let nested = try branch("内层：\(exact)", then: deepest, otherwise: fallback)
        let nestedGraph = WorkflowGraph(name: "嵌套：\(exact)", nodes: [nested])
        let outer = try branch(outerTitle, then: nestedGraph, otherwise: fallback)
        let graph = WorkflowGraph(name: exact, nodes: [outer])

        let toolID = try #require(UUID(uuidString: "10000000-0000-0000-0000-000000000001"))
        let toolGraphID = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000002"))
        let toolGraphRevision = try #require(UUID(uuidString: "20000000-0000-0000-0000-000000000003"))
        let toolNodeID = try #require(UUID(uuidString: "30000000-0000-0000-0000-000000000004"))
        let invocationID = try #require(UUID(uuidString: "40000000-0000-0000-0000-000000000005"))
        let invocationGraphID = try #require(UUID(uuidString: "50000000-0000-0000-0000-000000000006"))
        let invocationGraphRevision = try #require(UUID(uuidString: "50000000-0000-0000-0000-000000000007"))
        let toolVersion = 7
        let toolInputs: [WorkflowRecordField] = [.init("内容 e\u{301}", .text)]
        var toolInput = try #require(WorkflowRegistry.standard.operation("d.value.input")).definition.makeNode()
        toolInput.id = toolNodeID
        toolInput.title = "工具叶：\(exact)"
        toolInput.parameters["publicName"] = .text(toolInputs[0].name)
        toolInput.dataConfiguration = .init(value: .text("不会替代外部输入"))
        var toolGraph = WorkflowGraph(
            id: toolGraphID, revision: toolGraphRevision, name: "固定工具：\(exact)", nodes: [toolInput]
        )
        toolGraph.interface = .init(
            inputs: toolInputs,
            outputs: [.init(name: "output", nodeID: toolNodeID, schema: .text)]
        )
        let tool = WorkflowToolDefinition(id: toolID, version: toolVersion, name: "固定工具", graph: toolGraph)
        let toolDigest = try WorkflowPlanCompiler.digest(tool)
        var invocation = try #require(WorkflowRegistry.standard.operation("d.control.invoke")).definition.makeNode()
        invocation.id = invocationID
        invocation.title = "调用固定工具"
        invocation.dataConfiguration = .init(fields: toolInputs)
        invocation.control = .invoke(.init(id: toolID, version: toolVersion, digest: toolDigest))
        let invocationGraph = WorkflowGraph(
            id: invocationGraphID, revision: invocationGraphRevision, name: "执行固定工具", nodes: [invocation]
        )
        let plan = try WorkflowPlanCompiler().compile(
            invocationGraph, tools: [tool], target: invocationID, only: false
        )
        var checkpoint = WorkflowPlanCheckpoint(plan: plan)
        checkpoint.externalInputs[invocationID] = [toolInputs[0].name: .data(.text(exact))]
        let executor = WorkflowPlanExecutor(executeCall: { context in
            .outputs(["output": .data(try #require(context.node.dataConfiguration?.value))])
        }, save: { snapshot in
            try WorkflowCheckpointValidation.validate(snapshot, expected: plan)
        })
        checkpoint = try await executor.execute(checkpoint)
        var run = WorkflowRun(
            id: checkpoint.runID,
            graph: invocationGraph,
            targetNodeID: invocationID,
            steps: checkpoint.records.filter { $0.address.path.count == 1 }.map(\.step),
            status: .completed
        )
        run.planCheckpoint = checkpoint

        func exactStrings(in archive: WorkflowArchive) throws -> (title: String, field: String, fieldKey: String, leaf: String) {
            let storedOuter = try #require(archive.graphs.first?.nodes.first)
            guard case .branch(_, let storedNestedGraph, _) = storedOuter.control else {
                Issue.record("Expected persisted outer Branch")
                throw DIssue("missing outer Branch")
            }
            let storedNested = try #require(storedNestedGraph.nodes.first)
            guard case .branch(_, let storedDeepest, _) = storedNested.control else {
                Issue.record("Expected persisted nested Branch")
                throw DIssue("missing nested Branch")
            }
            let storedLeaf = try #require(storedDeepest.nodes.first?.dataConfiguration?.value)
            guard case .record(let storedFields, let storedValues) = storedLeaf else {
                Issue.record("Expected persisted leaf Record")
                throw DIssue("missing leaf Record")
            }
            let storedField = try #require(storedFields.first)
            let storedEntry = try #require(storedValues.first {
                $0.key.utf8.elementsEqual(storedField.name.utf8)
            })
            guard case .text(let leaf) = storedEntry.value else {
                Issue.record("Expected persisted leaf Text")
                throw DIssue("missing leaf Text")
            }
            return (storedOuter.title, storedField.name, storedEntry.key, leaf)
        }
        func expectExactUTF8(_ archive: WorkflowArchive) throws {
            let stored = try exactStrings(in: archive)
            #expect(stored.title.utf8.elementsEqual(outerTitle.utf8))
            #expect(stored.field.utf8.elementsEqual(leafFieldName.utf8))
            #expect(stored.fieldKey.utf8.elementsEqual(leafFieldName.utf8))
            #expect(stored.leaf.utf8.elementsEqual(exact.utf8))
            let storedInvocation = try #require(archive.graphs.dropFirst().first?.nodes.first)
            guard case .invoke(let reference) = storedInvocation.control else {
                Issue.record("Expected persisted tool invocation")
                throw DIssue("missing tool invocation")
            }
            #expect(reference.id == toolID)
            #expect(reference.version == toolVersion)
            #expect(reference.digest.utf8.elementsEqual(toolDigest.utf8))
        }

        let revision = try #require(try await store.workflowState().archive).revision
        let saved = try await store.saveWorkflow(
            graphs: [graph, invocationGraph], runs: [run], expectedRevision: revision, tools: [tool]
        )

        let immediate = try #require(try await store.workflowState().archive)
        #expect(immediate == saved)
        #expect(immediate.version == 2)
        #expect(immediate.graphs.first?.name == exact)
        #expect(immediate.tools?.first?.version == toolVersion)
        #expect(immediate.runs.first?.planCheckpoint?.externalInputs[invocationID]?[toolInputs[0].name] == .data(.text(exact)))
        try expectExactUTF8(immediate)
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        let encoded = try Data(contentsOf: store.rootURL.appendingPathComponent(pointer.relativePath))
        let diskDecoded = try JSONDecoder().decode(WorkflowArchive.self, from: encoded)
        #expect(diskDecoded == saved)
        #expect(diskDecoded.runs.first?.planCheckpoint?.externalInputs[invocationID]?[toolInputs[0].name] == .data(.text(exact)))
        try expectExactUTF8(diskDecoded)

        try await store.close()
        let reopened = try await ProjectStore.open(at: root)
        let decoded = try #require(try await reopened.workflowState().archive)
        #expect(decoded == saved)
        #expect(decoded.graphs.first?.name == exact)
        #expect(decoded.tools?.first?.id == toolID)
        #expect(decoded.tools?.first?.version == toolVersion)
        #expect(decoded.runs.first?.planCheckpoint?.externalInputs[invocationID]?[toolInputs[0].name] == .data(.text(exact)))
        try expectExactUTF8(decoded)
        try await reopened.close()
    }

    @Test func warmReadStillRejectsChangedSnapshotBytes() async throws {
        let (store, _) = try await fixture()
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        let path = store.rootURL.appendingPathComponent(pointer.relativePath)
        var bytes = try Data(contentsOf: path)
        bytes[0] = bytes[0] == 123 ? 91 : 123 // Same length and generation; digest differs.
        try bytes.write(to: path)
        await #expect(throws: (any Error).self) { _ = try await store.workflowState() }
        #expect(try Data(contentsOf: path) == bytes)
        try await store.close()
    }

    @Test func stableAssetIndexAcrossReopensPreservesActualUnicodeEdits() async throws {
        let (store, prior) = try await fixture()
        let root = store.rootURL
        var manifest = await store.snapshot()
        let pointer = try #require(manifest.workflowSnapshot)
        try await store.close()
        let file = root.appendingPathComponent(pointer.relativePath)
        let state = root.appendingPathComponent("project.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var graphs = try #require(json["graphs"] as? [[String: Any]])
        graphs[0]["name"] = "e\u{301}"
        json["graphs"] = graphs
        json["version"] = 4
        let keys = ["value:" + String(repeating: "b", count: 64), "value:" + String(repeating: "a", count: 64)]
        json["assetCollection"] = ["legacyRuntimeKeys": keys, "legacyAssetIDs": [], "excluded": [],
                                   "retained": [String: String](), "included": [String: String]()] as [String: Any]
        // Legal noncanonical serialization makes this deterministic regardless of Set iteration order.
        let original = try Data([0x20]) + JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        try original.write(to: file)
        manifest.workflowSnapshot = .init(generation: pointer.generation, byteCount: original.count,
            sha256: SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined())
        let header = try JSONEncoder().encode(manifest)
        try header.write(to: state)
        for _ in 0..<2 {
            let owner = try await ProjectStore.open(at: root)
            let old = try #require(try await owner.workflowState().archive)
            #expect(old.assetCollection?.legacyRuntimeKeys == Set(keys))
            let saved = try await owner.saveWorkflow(graphs: old.graphs, runs: old.runs, expectedRevision: old.revision)
            #expect(saved.revision == prior.revision)
            try await owner.close()
            #expect(try Data(contentsOf: state) == header)
            #expect(try Data(contentsOf: file) == original)
        }
        let owner = try await ProjectStore.open(at: root)
        let old = try #require(try await owner.workflowState().archive)
        var changed = old.graphs
        changed[0].name = "\u{e9}"
        #expect(changed == old.graphs)
        let edited = try await owner.saveWorkflow(graphs: changed, runs: old.runs, expectedRevision: old.revision)
        #expect(edited.revision != old.revision)
        try await owner.close()
        let check = try await ProjectStore.open(at: root)
        let loaded = try #require(try await check.workflowState().archive)
        #expect(Array(loaded.graphs[0].name.utf8) == [0xc3, 0xa9])
        #expect(loaded.assetCollection?.legacyRuntimeKeys == Set(keys))
        try await check.close()
    }

    @Test func warmReadStillRejectsExternalManifestChangeAndClosedStore() async throws {
        let (store, _) = try await fixture()
        var manifest = await store.snapshot()
        manifest.name = "外部修改"
        let bytes = try JSONEncoder().encode(manifest)
        let path = store.rootURL.appendingPathComponent("project.json")
        try bytes.write(to: path)
        await #expect(throws: ProjectStoreError.externalModification) { _ = try await store.workflowState() }
        try await store.close(preserveExternalChanges: true)
        await #expect(throws: (any Error).self) { _ = try await store.workflowState() }
        #expect(try Data(contentsOf: path) == bytes)
    }

    @Test func newRevisionAndAssetPublicationInvalidatePriorReadAndPreserveFailure() async throws {
        let (store, old) = try await fixture()
        var graph = try #require(old.graphs.first)
        graph.nodes[0].dataConfiguration?.value = .text("新草稿")
        let saved = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: old.revision)
        #expect(try await store.workflowState().archive == saved)
        await #expect(throws: (any Error).self) { _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: old.revision) }
        let before = try Data(contentsOf: store.rootURL.appendingPathComponent("project.json"))
        let assetID = UUID(), text = Data("不能丢失".utf8)
        await #expect(throws: (any Error).self) {
            _ = try await store.publishWorkflowAsset(data: text, mediaType: "text/plain", metadata: .init(), name: "输入", parents: [],
                operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: assetID,
                checkpoint: { if case .beforeManifest = $0 { throw DIssue("injected publication failure") } })
        }
        #expect(try Data(contentsOf: store.rootURL.appendingPathComponent("project.json")) == before)
        #expect(try await store.workflowState().archive == saved)
        let published = try await store.publishWorkflowAsset(data: text, mediaType: "text/plain", name: "输入", operationID: "d.text.input", assetID: assetID)
        let withAsset = try #require(try await store.workflowState().archive)
        #expect(withAsset.assets.map(\.reference) == [published.record.reference])
        _ = try await store.updateAsset(id: assetID, name: "重命名", note: "不改变流程快照")
        #expect(try await store.workflowState().archive == withAsset)
        #expect(await store.snapshot().assets.first?.name == "重命名")
        #expect(try await store.workflowData(published.record.reference) == text)
        // A warmed read does not make newly submitted invalid data trusted.
        graph.nodes[0].operationID = "future.unknown"
        await #expect(throws: (any Error).self) {
            _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: withAsset.revision)
        }
        #expect(try await store.workflowState().archive == withAsset)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowState().archive == withAsset)
        #expect(try await reopened.workflowData(published.record.reference) == text)
        try await reopened.close()
    }

    @Test func durableWorkflowWriteFailuresNeverPublishCandidateCacheAndRetrySameAsset() async throws {
        for boundary in [WorkflowStoreCheckpoint.snapshotDurable, .beforeManifest] {
            let (store, saved) = try await fixture()
            let manifest = store.rootURL.appendingPathComponent("project.json")
            let before = try Data(contentsOf: manifest)
            let assetID = UUID(), text = Data("失败边界 e\u{301} 👩🏽‍🎨".utf8)
            await #expect(throws: (any Error).self) {
                _ = try await store.publishWorkflowAsset(
                    data: text, mediaType: "text/plain", metadata: .init(), name: "候选", parents: [],
                    operationID: "d.text.input", stepID: nil, request: nil, details: [:], assetID: assetID,
                    checkpoint: { point in
                        switch (boundary, point) {
                        case (.snapshotDurable, .snapshotDurable), (.beforeManifest, .beforeManifest):
                            throw DIssue("injected durable boundary failure")
                        default:
                            break
                        }
                    }
                )
            }
            #expect(try Data(contentsOf: manifest) == before)
            #expect(await store.snapshot().assets.isEmpty)
            #expect(try await store.workflowState().archive == saved)

            let published = try await store.publishWorkflowAsset(
                data: text, mediaType: "text/plain", name: "候选", operationID: "d.text.input", assetID: assetID
            )
            let retried = try #require(try await store.workflowState().archive)
            #expect(published.asset.id == assetID)
            #expect(retried.assets.map(\.reference) == [published.record.reference])
            #expect(try await store.workflowData(published.record.reference) == text)
            try await store.close()
        }
    }

    /// Opt-in timing on an independent copy; never opens the supplied source for mutation.
    /// No speed threshold: correctness checks above remain the acceptance criteria.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_WORKFLOW_READ_BENCHMARK_PROJECT"] != nil))
    func measureRepeatedReadOnProjectCopy() async throws {
        let source = try #require(ProcessInfo.processInfo.environment["D_WORKFLOW_READ_BENCHMARK_PROJECT"])
        let temporary = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let copy = URL(fileURLWithPath: temporary).appendingPathComponent("read-benchmark-\(UUID()).dproject")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: copy)
        let store = try await ProjectStore.open(at: copy)
        let coldStart = ContinuousClock.now
        var archive = try #require(try await store.workflowState().archive)
        let coldDuration = coldStart.duration(to: .now)
        var saveDurations: [Double] = [], postSaveReadDurations: [Double] = []
        var historyCounts: [Int] = [], snapshotBytes: [Int] = []
        for cycle in 1...5 {
            var graphs = archive.graphs
            if graphs.isEmpty {
                graphs = [WorkflowGraph(name: "SAVE benchmark edit \(cycle)")]
            } else {
                graphs[0].name += " • SAVE edit \(cycle)"
                graphs[0].revision = UUID()
            }
            let saveStart = ContinuousClock.now
            let saved = try await store.saveWorkflow(
                graphs: graphs, runs: archive.runs, expectedRevision: archive.revision, tools: archive.tools
            )
            let saveDuration = saveStart.duration(to: .now)
            let readStart = ContinuousClock.now
            let read = try #require(try await store.workflowState().archive)
            let readDuration = readStart.duration(to: .now)
            #expect(read == saved)
            let pointer = try #require(await store.snapshot().workflowSnapshot)
            #expect(try Data(contentsOf: store.rootURL.appendingPathComponent(pointer.relativePath)).count == pointer.byteCount)
            saveDurations.append(Double(saveDuration.components.seconds) + Double(saveDuration.components.attoseconds) / 1e18)
            postSaveReadDurations.append(Double(readDuration.components.seconds) + Double(readDuration.components.attoseconds) / 1e18)
            historyCounts.append(saved.runs.count)
            snapshotBytes.append(pointer.byteCount)
            archive = saved
        }
        let coldSeconds = Double(coldDuration.components.seconds) + Double(coldDuration.components.attoseconds) / 1e18
        print("WORKFLOW_READ_BENCHMARK cycle_count=5 cold_read_seconds=\(coldSeconds) save_seconds=\(saveDurations) post_save_read_seconds=\(postSaveReadDurations) history_counts=\(historyCounts) snapshot_bytes=\(snapshotBytes) copy=\(copy.path)")
        try await store.close()
    }

    @Test func missingFileAndRelocatedStoreNeverReturnCachedData() async throws {
        let (store, archive) = try await fixture()
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        let file = store.rootURL.appendingPathComponent(pointer.relativePath)
        let held = file.appendingPathExtension("held")
        try FileManager.default.moveItem(at: file, to: held)
        await #expect(throws: (any Error).self) { _ = try await store.workflowState() }
        try FileManager.default.moveItem(at: held, to: file)
        #expect(try await store.workflowState().archive == archive)
        let moved = store.rootURL.appendingPathExtension("moved.dproject")
        try FileManager.default.moveItem(at: store.rootURL, to: moved)
        await #expect(throws: (any Error).self) { _ = try await store.workflowState() }
        let replacement = try await store.relocated(to: moved)
        await #expect(throws: (any Error).self) { _ = try await store.workflowState() }
        #expect(try await replacement.workflowState().archive == archive)
        try await replacement.close()
    }
}
