import CryptoKit
import Darwin
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite(.serialized)
struct ModelLibraryTests {
    enum IndexFault: String, CaseIterable, Sendable {
        case missing, truncated, changedByte, unknownField, newerVersion
    }

    @Test(arguments: IndexFault.allCases)
    func rc01IndexFailureKeepsOriginalAndBlocksWrites(_ fault: IndexFault) async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let index = f.state.appendingPathComponent("index.json")
        let id: ModelID
        do {
            let owner = try await f.library()
            id = try await owner.registerExisting(at: f.source, catalogID: f.entry.id)
            try await owner.shutdown()
        }
        var bytes = try Data(contentsOf: index)
        let expectedCode: String
        switch fault {
        case .missing:
            try FileManager.default.removeItem(at: index)
            expectedCode = "model.library.indexMissing"
        case .truncated:
            bytes.removeLast()
            expectedCode = "model.library.indexRecovery"
        case .changedByte:
            // Valid JSON and revision syntax, but no longer the registered recipe.
            let revision = try #require(bytes.range(of: Data(f.entry.revision.utf8)))
            bytes[revision.lowerBound] = 0x62
            expectedCode = "model.library.indexRecovery"
        case .unknownField:
            let record = try #require(bytes.range(of: Data(#""record":{"#.utf8)))
            bytes.insert(contentsOf: #""futureField":null,"#.utf8, at: record.upperBound)
            expectedCode = "model.library.indexRecovery"
        case .newerVersion:
            var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            object["schemaVersion"] = 3
            bytes = try JSONSerialization.data(withJSONObject: object)
            expectedCode = "model.library.indexNewer"
        }
        if fault != .missing { try bytes.write(to: index) }
        let before = try FileManager.default.contentsOfDirectory(atPath: f.state.path).sorted()
        let credentials = ModelCredentialServices(
            validate: { _ in Issue.record("Unexpected credential validation") },
            insert: { _, _ in Issue.record("Unexpected credential write") },
            read: { _ in Issue.record("Unexpected credential read"); return "" },
            remove: { _ in Issue.record("Unexpected credential removal") })
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry],
                                             credentialServices: credentials, tolerateInvalidIndex: true)
        #expect(library.indexFailure?.presentation.code == expectedCode)
        let snapshot = await library.checkAvailability()
        #expect(snapshot.records.isEmpty && snapshot.downloads.isEmpty && snapshot.connectedRootID == nil)
        #expect(await library.storageStatus(defaultRoot: f.destination).downloadURL == nil)
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: f.destination) }
        await #expect(throws: ModelLibraryError.self) {
            try await library.connectDownloadToken("hf_controlled_fixture", saveToKeychain: true)
        }
        await #expect(throws: ModelLibraryError.self) { try await library.disconnectDownloadCredential() }
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.enqueueDownloads([f.entry.id], startIfIdle: false)
        }
        await #expect(throws: ModelLibraryError.self) { try await library.pauseQueue() }
        await #expect(throws: ModelLibraryError.self) { try await library.resumeQueue() }
        await #expect(throws: ModelLibraryError.self) { try await library.clearDownloadHistory([]) }
        await #expect(throws: ModelLibraryError.self) { try await library.remove(id) }
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        }
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.acquireKnownResource(.init(directory: f.source, revision: f.entry.revision))
        }
        try await library.shutdown()
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.state.path).sorted() == before)
        if fault != .missing { #expect(try Data(contentsOf: index) == bytes) }
    }

    // Replacing a nested leaf with identical bytes changes neither the selected
    // root nor the digest. Confirmation still belongs to the original node.
    @Test func folderProbeIsShallowReadOnlyAndRechecksEachSelection() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fm = FileManager.default
        let root = f.root.appendingPathComponent("Probe", isDirectory: true)
        let nested = root.appendingPathComponent("Families", isDirectory: true)
        let deep = nested.appendingPathComponent("TooDeep", isDirectory: true)
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        let first = root.appendingPathComponent("A")
        let second = nested.appendingPathComponent("A")
        let damaged = root.appendingPathComponent("Bad")
        let link = root.appendingPathComponent("Link")
        for url in [first, second, damaged, link, deep.appendingPathComponent("A")] {
            try fm.copyItem(at: f.source, to: url)
        }
        let file = "weights/payload.bin"
        let symlink = link.appendingPathComponent(file)
        try fm.removeItem(at: symlink)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: f.source.appendingPathComponent(file))
        try fm.createSymbolicLink(at: root.appendingPathComponent("Alias"), withDestinationURL: first)
        let bad = damaged.appendingPathComponent(file)
        var data = try Data(contentsOf: bad)
        data[0] ^= 1
        try data.write(to: bad)
        var ids: [ModelID] = []
        do {
            let library = try await f.library(availableBytes: 1)
            let choices = try await library.inspectLocalCandidates(at: root, validatePrepared: nil)
            #expect(choices.compactMap(\.discoveredPath) == ["A", "Bad", "Families/A"])
            #expect(choices.allSatisfy { !$0.previouslyAdded && $0.supportsOriginal && $0.estimatedBytes == f.entry.totalBytes })
            #expect(await library.snapshot().records.isEmpty)
            let corrupt = try #require(choices.first { $0.discoveredPath == "Bad" })
            await #expect(throws: ModelLibraryError.self) {
                _ = try await library.registerLocalFiles(corrupt, storage: .external, validatePrepared: nil)
            }
            for selection in choices where selection.discoveredPath != "Bad" {
                ids.append(try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil))
            }
            #expect(Set(ids).count == 2)
            try await library.shutdown()
        }
        let reopened = try await f.library(availableBytes: 1)
        let scanned = try await reopened.inspectLocalCandidates(at: root, validatePrepared: nil)
        #expect(scanned.filter(\.previouslyAdded).compactMap(\.discoveredPath) == ["A", "Families/A"])
        for (id, path) in zip(ids, [first, second]) {
            #expect(try await reopened.resolve(id).directory.path == path.path)
        }
        let stale = try #require(scanned.first { $0.discoveredPath == "Families/A" })
        try fm.moveItem(at: second, to: deep.appendingPathComponent("moved"))
        try fm.createSymbolicLink(at: second, withDestinationURL: first)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await reopened.registerLocalFiles(stale, storage: .external, validatePrepared: nil)
        }
        try await reopened.shutdown()
    }

    @Test func r5OriginalSelectionPinsNestedFilesUntilConfirmation() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let id: ModelID
        do {
            let library = try await f.library(availableBytes: 1)
            let choices = try await library.inspectLocalCandidates(at: f.source, validatePrepared: nil)
            let selected = try #require(choices.first)
            let leaf = f.source.appendingPathComponent("weights/payload.bin")
            try Data(contentsOf: leaf).write(to: leaf, options: .atomic)
            #expect(try ModelDirectory(f.source).identity == selected.rootIdentity)
            await #expect(throws: ModelLibraryError.self) {
                _ = try await library.registerLocalFiles(selected, storage: .external, validatePrepared: nil)
            }
            #expect(await library.snapshot().records.isEmpty)
            let fresh = try await library.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
            id = try await library.registerLocalFiles(fresh, storage: .external, validatePrepared: nil)
            let lease = try await library.acquire(id)
            #expect(lease.reference.directory.path == f.source.path)
            await library.release(lease)
            try await library.shutdown()
        }
        let reopened = try await f.library(availableBytes: 1)
        #expect(try await reopened.resolve(id).directory.path == f.source.path)
        #expect(await reopened.snapshot().downloads.isEmpty)
        try await reopened.shutdown()
    }

    @Test func r5ReconnectCannotBindOriginalToManagedCopy() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        try await library.configureRoot(at: f.destination)
        let original = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        let copy = try await library.copyExistingToLibrary(original)
        let managed = try await library.resolve(copy).directory
        await #expect(throws: ModelLibraryError.self) { try await library.rebind(original, to: managed) }
        #expect(try await library.resolve(original).directory.path == f.source.path)
        let pin = try await library.acquire(copy)
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: f.destination) }
        await library.release(pin)
        try await library.configureRoot(at: f.destination)
        #expect(try await library.resolve(copy).directory.path == managed.path)
        try await library.shutdown()
    }

    @Test(arguments: [false, true])
    func r5ForeignInspectionReleasesReadLock(shutdown: Bool) async throws {
        let f = try LibraryFixture(payloadBytes: 64 * 1024 * 1024); defer { f.clean() }
        let owner = try await f.library()
        try await owner.configureRoot(at: f.destination)
        _ = try await owner.registerExisting(at: f.source, catalogID: f.entry.id, storage: .managed)
        try await owner.shutdown()
        let before = try ModelDirectory(f.destination).entries()
        let reader = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("reader"), catalog: [f.entry])
        let lock = try ModelDirectory(f.destination).openFile(".d-model-library/library.lock", writing: true)
        defer { Darwin.close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        try #require(flock(lock, LOCK_UN) == 0)

        // Intervene only after observing contention on the real source lock.
        // A probe can itself briefly exclude the reader, so retry that race.
        for _ in 0..<3 {
            let inspection = Task { try await reader.inspectLocalCandidates(at: f.destination, validatePrepared: nil) }
            var held = false
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(1))
                if flock(lock, LOCK_EX | LOCK_NB) != 0 {
                    held = errno == EWOULDBLOCK
                    break
                }
                try #require(flock(lock, LOCK_UN) == 0)
            }
            guard held else {
                inspection.cancel()
                _ = await inspection.result
                continue
            }
            if shutdown {
                try await reader.shutdown()
                // Check before joining the caller. Shutdown must do its own drain.
                #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
                #expect(flock(lock, LOCK_UN) == 0)
            } else {
                inspection.cancel()
            }
            await #expect(throws: CancellationError.self) { _ = try await inspection.value }
            #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
            #expect(flock(lock, LOCK_UN) == 0)
            if !shutdown {
                let choices = try await reader.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
                #expect(choices.count == 1)
                try await reader.shutdown()
            }
            #expect(try ModelDirectory(f.destination).entries() == before)
            return
        }
        Issue.record("Did not observe a shared lock during foreign inspection")
        try await reader.shutdown()
    }

    @Test func r5ClosedLibraryRejectsNewForeignInspection() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let owner = try await f.library()
        try await owner.configureRoot(at: f.destination)
        _ = try await owner.registerExisting(at: f.source, catalogID: f.entry.id, storage: .managed)
        try await owner.shutdown()
        let reader = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("reader"), catalog: [f.entry])
        try await reader.shutdown()
        do {
            _ = try await reader.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
            Issue.record("Accepted inspection after shutdown")
        } catch let error as ModelLibraryError {
            #expect(error.presentation.code == "model.failure.libraryShuttingDown")
        }
    }

    // A second lock inode at the same path does not protect the inspected library.
    @Test(arguments: ["library.lock", "owner.json"])
    func r5ForeignCopyRequiresInspectedAuthority(file: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let owner = try await f.library()
        try await owner.configureRoot(at: f.destination)
        _ = try await owner.registerExisting(at: f.source, catalogID: f.entry.id, storage: .managed)
        try await owner.shutdown()
        let index = f.state.appendingPathComponent("index.json")
        let before = try Data(contentsOf: index)
        let peer = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("peer"), catalog: [f.entry])
        let destination = f.root.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await peer.configureRoot(at: destination)
        let choices = try await peer.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        let selected = try #require(choices.first)
        let authority = f.destination.appendingPathComponent(".d-model-library/" + file)
        try Data(contentsOf: authority).write(to: authority, options: .atomic)
        await #expect(throws: ModelLibraryError.self) { _ = try await peer.localFileSpace(selected) }
        await #expect(throws: ModelLibraryError.self) {
            _ = try await peer.registerLocalFiles(selected, storage: .managed, validatePrepared: nil)
        }
        let snapshot = await peer.snapshot()
        #expect(snapshot.records.isEmpty && snapshot.downloads.isEmpty)
        #expect(try Data(contentsOf: index) == before)
        try await peer.shutdown()
    }

    // Staging can look like a complete original before publication. Neither a
    // persistent reference nor a nested new library may claim that directory.
    @Test func r5ForeignStagingCannotBecomeAnOriginalOrLibraryRoot() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let owner = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("owner"), catalog: [f.entry])
        try await owner.configureRoot(at: f.destination)
        let library = try await f.library()
        let stage = f.destination.appendingPathComponent(".d-model-library/Staging/" + UUID().uuidString + "/Content")
        try f.writeModel(at: stage)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.inspectLocalCandidates(at: stage, validatePrepared: nil)
        }
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.registerExisting(at: stage, catalogID: f.entry.id)
        }
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: stage) }
        #expect(!FileManager.default.fileExists(atPath: stage.appendingPathComponent(".d-model-library").path))
        #expect(await library.snapshot().records.isEmpty)
        try await library.shutdown()
        try await owner.shutdown()
    }

    // Free bytes cover one write, but the held queue already claims it.
    @Test func r5CopyQuoteIncludesRemainingQueueWritesOnce() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let available = f.entry.totalBytes + 64 * 1024 * 1024
        let library = try await f.library(availableBytes: available)
        try await library.configureRoot(at: f.destination)
        try await library.pauseQueue()
        _ = try await library.enqueueDownloads([f.entry.id], startIfIdle: false)
        let selected = try await library.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
        let quote = try #require(await library.localFileSpace(selected))
        #expect(quote.additionalBytes == f.entry.totalBytes && quote.availableBytes == available)
        #expect(quote.requiredFreeBytes == available + f.entry.totalBytes)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.registerLocalFiles(selected, storage: .managed, validatePrepared: nil)
        }
        #expect(await library.snapshot().downloads.count == 1)
        try await library.shutdown()
    }

    @Test func projectCopyDoesNotNeedTheMissingCatalogDefinition() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let source = f.root.appendingPathComponent("Original.dproject")
        let target = f.root.appendingPathComponent("Recovered.dproject")
        let project = try await ProjectStore.create(at: source, name: "Original")
        let saved = try await project.saveDraft(.init(prompt: "保留原稿"))
        try await project.close()
        let manifest = source.appendingPathComponent(ProjectStore.manifestFilename)
        let before = try Data(contentsOf: manifest)
        do {
            let library = try await f.library()
            _ = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
            try await library.shutdown()
        }
        let file = f.state.appendingPathComponent("index.json")
        let index = try Data(contentsOf: file)
        let other = ModelCatalogEntry(id: "other", title: "Other", repository: f.entry.repository,
            revision: f.entry.revision, files: f.entry.files, imageProfile: .flux2Klein)
        do {
            _ = try await ModelLibrary(stateDirectory: f.state, catalog: [other])
            Issue.record("A different catalog ID must not take over the installation")
        } catch let error as ModelLibraryError {
            #expect(error.presentation.code == "model.failure.modelIndexMismatch")
        }
        try await ProjectBackup.copyReadOnlyProject(at: source, to: target)
        let copy = try await ProjectStore.open(at: target)
        let recovered = await copy.snapshot()
        #expect(recovered.id == saved.id && recovered.instanceID != saved.instanceID)
        #expect(recovered.draft == saved.draft)
        try await copy.close()
        #expect(try Data(contentsOf: manifest) == before)
        #expect(try Data(contentsOf: file) == index)
    }

    @Test(arguments: ["known", "catalogID", "index", "stored", "record", "control", "download", "snapshot"])
    func openingAnUnrecognizedIndexPreservesItsBytes(change: String) async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let task: ModelDownloadTask
        do {
            let library = try await f.library()
            try await library.configureRoot(at: f.destination)
            task = try await library.enqueueDownloads([f.entry.id], startIfIdle: false)[0]
            try await library.shutdown()
        }
        let file = f.state.appendingPathComponent("index.json")
        var index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var records = try #require(index["records"] as? [[String: Any]])
        var downloads = try #require(index["downloads"] as? [[String: Any]])
        var record = try #require(records[0]["record"] as? [String: Any])
        var control = try #require(records[0]["control"] as? [String: Any])
        var snapshot = try #require(downloads[0]["acquisitionSnapshot"] as? [String: Any])
        // Omitted fields, explicit optional nulls and arbitrary argument keys are legal.
        record.removeValue(forKey: "registrationState")
        index["downloadCredentialBookmark"] = NSNull()
        record["directory"] = NSNull()
        control["lastAccessCheck"] = NSNull()
        downloads[0]["completedAt"] = NSNull()
        downloads[0]["errorArguments"] = ["future": "diagnostic"]
        switch change {
        case "known": break
        case "catalogID": record["catalogID"] = "absent-from-fixture"
        case "index": index["future"] = NSNull()
        case "stored": records[0]["future"] = true
        case "record": record["future"] = ["version": 3]
        case "control": control["future"] = 1
        case "download": downloads[0]["future"] = "policy"
        case "snapshot": snapshot["future"] = []
        default: Issue.record("Invalid fixture"); return
        }
        records[0]["record"] = record
        records[0]["control"] = control
        downloads[0]["acquisitionSnapshot"] = snapshot
        index["records"] = records
        index["downloads"] = downloads
        let original = try JSONSerialization.data(withJSONObject: index, options: [.prettyPrinted])
        try original.write(to: file)
        if change == "known" {
            let library = try await f.library()
            let state = await library.snapshot()
            #expect(state.downloads.first?.id == task.id)
            #expect(state.resources.first?.id == task.resourceID)
            #expect(state.downloads.first?.errorArguments?["future"] == "diagnostic")
            try await library.shutdown()
            return
        }
        do {
            _ = try await f.library()
            Issue.record("Opened an unrecognized model index")
        } catch let error as ModelLibraryError {
            let expected = change == "catalogID" ? "model.failure.modelIndexMismatch" : "model.failure.libraryIndexInvalid"
            #expect(error.presentation.code == expected)
        }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test(arguments: ["owner.json", "library.lock"])
    func detachedAuthorityCannotDeleteManagedContents(file: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        try await library.configureRoot(at: f.destination)
        #expect(await library.snapshot().connectedRootID != nil)
        let copy = try await library.registerExisting(at: f.source, catalogID: f.entry.id, storage: .managed)
        let original = try await library.resolve(copy).directory
        let target = f.destination.appendingPathComponent(".d-model-library").appendingPathComponent(file)
        try Data((file == "library.lock" ? "" : UUID().uuidString).utf8).write(to: target, options: .atomic)
        #expect(await library.snapshot().connectedRootID == nil)
        do {
            let pin = try await library.acquire(copy)
            await library.release(pin)
            Issue.record("Stale root acquired an installation")
        } catch is ModelLibraryError {}
        await #expect(throws: ModelLibraryError.self) {
            try await library.deleteOwnedCopy(.init(rawValue: copy.rawValue))
        }
        #expect(FileManager.default.fileExists(atPath: original.appendingPathComponent("config.json").path))
        try await library.shutdown()
    }

    @Test(arguments: ["owner.json", "library.lock"])
    func replacedLibraryAuthorityCannotAuthorizeEnqueueOrCopy(file: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        try await library.configureRoot(at: f.destination)
        let snapshot = await library.snapshot()
        let id = try #require(snapshot.connectedRootID)
        let selection = try await library.inspectLocalCandidates(at: f.source, validatePrepared: nil)
        let target = f.destination.appendingPathComponent(".d-model-library").appendingPathComponent(file)
        // Atomic replacement changes the inode even for an empty lock file.
        try Data((file == "library.lock" ? "" : UUID().uuidString).utf8).write(to: target, options: .atomic)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.enqueueDownloads([f.entry.id], startIfIdle: false, expectedRoot: id)
        }
        #expect(await library.snapshot().records.isEmpty)
        let local = try #require(selection.first)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.registerLocalFiles(local, storage: .managed, validatePrepared: nil)
        }
        #expect(await library.snapshot().records.isEmpty)
        try await library.shutdown()
    }

    // A root grant should survive a cold open even without a destination.
    // Inference and backup must exclude writers until the last release.
    @Test func r5ForeignRootReferenceReopensAndPinsEveryLease() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let owner = try await f.library()
        try await owner.configureRoot(at: f.destination)
        let managed = try await owner.registerExisting(at: f.source, catalogID: f.entry.id, storage: .managed)
        let leaf = try await owner.resolve(managed).directory
        try await owner.shutdown()
        let index = f.state.appendingPathComponent("index.json")
        let before = try Data(contentsOf: index)
        let stray = leaf.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try Data("not an installation".utf8).write(to: stray, options: .withoutOverwriting)
        let inventory = try ModelDirectory(f.destination).entries()
        let state = f.root.appendingPathComponent("reader")
        var reader: ModelLibrary? = try await ModelLibrary(stateDirectory: state, catalog: [f.entry], availableBytesOverride: 0)
        let choices = try await reader!.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        let selection = try #require(choices.first)
        let id = try await reader!.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        #expect(id != managed)
        #expect(try await reader!.registerLocalFiles(selection, storage: .external, validatePrepared: nil) == id)
        try await reader!.shutdown(); reader = nil
        // A v2 reader must fail before rewriting the index without the grant.
        enum LegacyStorage: String, Decodable { case managed, external }
        struct LegacyIndex: Decodable {
            struct Row: Decodable {
                struct Record: Decodable { let storage: LegacyStorage }
                let record: Record
            }
            let records: [Row]
        }
        let bytes = try Data(contentsOf: state.appendingPathComponent("index.json"))
        #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(LegacyIndex.self, from: bytes) }

        let reopened = try await ModelLibrary(stateDirectory: state, catalog: [f.entry])
        let snapshot = await reopened.snapshot()
        #expect(snapshot.records.map(\.id) == [id] && snapshot.downloads.isEmpty && snapshot.connectedRootID == nil)
        #expect(snapshot.records.first?.storage.rawValue == "foreignLibrary")
        #expect(snapshot.records.first?.availability == .available)
        #expect(snapshot.resources.first?.fileUse.rawValue == "foreignLibrary")
        let cold = try await reopened.acquire(id)
        let reference = cold.reference
        #expect(reference.directory.path == leaf.path)
        await reopened.release(cold)
        let resource = try #require(snapshot.resources.first)
        let lock = try ModelDirectory(f.destination).openFile(".d-model-library/library.lock", writing: true)
        defer { Darwin.close(lock) }
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.acquire(id) }
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.acquireForBackup(id) }
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.acquireKnownResource(reference) }
        await #expect(throws: ModelLibraryError.self) { try await reopened.reverifyResource(resource.id) }
        #expect(await reopened.checkAvailability().records.first?.availability == .unavailable)
        #expect(flock(lock, LOCK_UN) == 0)
        try await reopened.reverifyResource(resource.id)
        let lease = try await reopened.acquire(id)
        #expect(lease.reference.directory.path == leaf.path)
        #expect(flock(lock, LOCK_EX | LOCK_NB) != 0)
        let backup = try await reopened.acquireForBackup(id)
        await reopened.release(lease)
        #expect(flock(lock, LOCK_EX | LOCK_NB) != 0)
        await #expect(throws: ModelLibraryError.self) { try await reopened.remove(id) }
        await reopened.release(backup)
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        #expect(flock(lock, LOCK_UN) == 0)
        await #expect(throws: ModelLibraryError.self) { try await reopened.rebind(id, to: f.source) }
        try await reopened.unregister(id)
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.acquireKnownResource(reference) }
        try await reopened.registerResource(resource.id)
        let acquired = try await reopened.acquireKnownResource(reference)
        let known = try #require(acquired)
        #expect(flock(lock, LOCK_EX | LOCK_NB) != 0)
        await reopened.release(known)
        try await reopened.remove(id)
        #expect(await reopened.snapshot().records.isEmpty)
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.acquireKnownResource(reference) }
        try await reopened.shutdown()
        #expect(try Data(contentsOf: index) == before)
        #expect(try ModelDirectory(f.destination).entries() == inventory)
    }

    @Test func r5ForeignCopyOnlyFirstCannotHideExactInstallations() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let owner = try await f.library()
        try await owner.configureRoot(at: f.destination)
        try await owner.shutdown()
        let parent = f.destination.appendingPathComponent(".d-model-library/Installations")
        let a = parent.appendingPathComponent("00000000-0000-4000-8000-000000000001")
        let b = parent.appendingPathComponent("00000000-0000-4000-8000-000000000002")
        let c = parent.appendingPathComponent("00000000-0000-4000-8000-000000000003")
        try f.writeModel(at: a)
        try Data([1]).write(to: a.appendingPathComponent("README"))
        try f.writeModel(at: b)
        let reader = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("reader"),
                                            catalog: [f.entry], availableBytesOverride: 0)
        let one = try await reader.inspectLocalCandidates(at: f.destination, catalogID: f.entry.id, validatePrepared: nil)
        #expect(one.map { $0.directory.path } == [b.path])
        #expect(one.first?.supportsOriginal == true)
        try f.writeModel(at: c)
        let before = try ModelDirectory(f.destination).entries()
        let both = try await reader.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        #expect(Set(both.map { $0.directory.path }) == Set([b.path, c.path]))
        #expect(both.allSatisfy { $0.supportsOriginal })
        #expect(await reader.snapshot().records.isEmpty)
        let selected = try #require(both.first { $0.directory.path == c.path })
        let id = try await reader.registerLocalFiles(selected, storage: .external, validatePrepared: nil)
        #expect(try await reader.resolve(id).directory.path == c.path)
        let other = try #require(both.first { $0.directory.path == b.path })
        let otherID = try await reader.registerLocalFiles(other, storage: .external, validatePrepared: nil)
        #expect(otherID != id)
        #expect(try await reader.resolve(otherID).directory.path == b.path)
        #expect(try await reader.resolve(id).directory.path == c.path)
        #expect(await reader.snapshot().downloads.isEmpty)
        #expect(try ModelDirectory(f.destination).entries() == before)
        try await reader.shutdown()
    }

    @Test(arguments: ["expired", "remounted", "differentVolume"])
    func r5ForeignReselectionUsesFreshGrantAndPinnedIdentity(scenario: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        try await f.r51InstallForeignSource()
        let before = try ModelDirectory(f.destination).entries()
        let (id, original) = try await f.r51ExpireForeignGrant(scenario: scenario)
        let selectedRoot = scenario == "remounted" ? f.root.appendingPathComponent("remounted") : f.destination
        if scenario == "remounted" { try FileManager.default.moveItem(at: f.destination, to: selectedRoot) }
        let refreshed: ModelID
        let selected: ModelReference
        do {
            let reader = try await f.r51OpenReader()
            #expect(await reader.snapshot().records.first?.availability == .unavailable)
            let choices = try await reader.inspectLocalCandidates(at: selectedRoot, validatePrepared: nil)
            let fresh = try #require(choices.first)
            refreshed = try await reader.registerLocalFiles(fresh, storage: .external, validatePrepared: nil)
            if scenario == "differentVolume" {
                #expect(refreshed != id)
                await #expect(throws: (any Error).self) { _ = try await reader.acquire(id) }
            } else {
                #expect(refreshed == id)
            }
            let lease = try await reader.acquire(refreshed)
            selected = lease.reference
            if scenario == "differentVolume" {
                #expect(original.directory.path == selected.directory.path)
                #expect(original.revision == selected.revision)
                #expect(original != selected)
            }
            await #expect(throws: ModelLibraryError.self) {
                _ = try await reader.registerLocalFiles(fresh, storage: .external, validatePrepared: nil)
            }
            await reader.release(lease)
            try await reader.shutdown()
        }
        let reopened = try await f.r51OpenReader()
        let snapshot = await reopened.snapshot()
        #expect(Set(snapshot.records.map(\.id)) == Set([id, refreshed]))
        #expect(snapshot.downloads.isEmpty)
        let lease = try await reopened.acquire(refreshed)
        #expect(lease.reference.directory.path.hasPrefix(selectedRoot.path + "/.d-model-library/Installations/"))
        #expect(lease.reference == selected)
        await reopened.release(lease)
        if scenario == "differentVolume" {
            #expect(snapshot.records.first { $0.id == id }?.availability == .unavailable)
            await #expect(throws: (any Error).self) { _ = try await reopened.acquire(id) }
            let acquired = try await reopened.acquireKnownResource(selected)
            let known = try #require(acquired)
            #expect(known.reference == selected)
            let held = await reopened.snapshot()
            #expect(held.records.first { $0.id == id }?.activeLeaseCount == 0)
            #expect(held.records.first { $0.id == refreshed }?.activeLeaseCount == 1)
            await reopened.release(known)
        }
        #expect(try ModelDirectory(selectedRoot).entries() == before)
        try await reopened.shutdown()
    }

    // Byte-identical replacements invalidate authority even when SHA still matches.
    @Test(arguments: ["library.lock", "owner.json", "weights/payload.bin"])
    func r5ForeignReferenceRejectsReplacementAfterRegistration(file: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let owner = try await f.library()
        try await owner.configureRoot(at: f.destination)
        _ = try await owner.registerExisting(at: f.source, catalogID: f.entry.id, storage: .managed)
        try await owner.shutdown()
        let reader = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("reader"), catalog: [f.entry])
        let choices = try await reader.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        let selection = try #require(choices.first)
        let lock = try ModelDirectory(f.destination).openFile(".d-model-library/library.lock", writing: true)
        defer { Darwin.close(lock) }
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await reader.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        }
        #expect(await reader.snapshot().records.isEmpty)
        #expect(flock(lock, LOCK_UN) == 0)
        let id = try await reader.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        let base = file.contains("/") ? selection.directory : f.destination.appendingPathComponent(".d-model-library")
        let target = base.appendingPathComponent(file)
        try Data(contentsOf: target).write(to: target, options: .atomic)
        await #expect(throws: ModelLibraryError.self) { _ = try await reader.acquire(id) }
        await #expect(throws: ModelLibraryError.self) { _ = try await reader.resolve(id) }
        await #expect(throws: ModelLibraryError.self) {
            _ = try await reader.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        }
        let refreshed = try await reader.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        let fresh = try #require(refreshed.first)
        let replacement = try await reader.registerLocalFiles(fresh, storage: .external, validatePrepared: nil)
        #expect(replacement != id)
        #expect(try await reader.registerLocalFiles(fresh, storage: .external, validatePrepared: nil) == replacement)
        #expect(try await reader.resolve(replacement).directory == selection.directory)
        await #expect(throws: ModelLibraryError.self) { _ = try await reader.acquire(id) }
        let snapshot = await reader.snapshot()
        #expect(Set(snapshot.records.map(\.id)) == Set([id, replacement]))
        #expect(snapshot.downloads.isEmpty)
        try await reader.shutdown()
    }

    // Copy projects only verified paths. An engine reading in place would
    // also see an unverified sidecar, so that choice must remain disabled.
    @Test func r5ForeignUnlistedFileAllowsOnlyIndependentCopy() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let owner = try await f.library()
        try await owner.configureRoot(at: f.destination)
        let managed = try await owner.registerExisting(at: f.source, catalogID: f.entry.id, storage: .managed)
        let leaf = try await owner.resolve(managed).directory
        try await owner.shutdown()
        try Data([1]).write(to: leaf.appendingPathComponent("unlisted"))
        let before = try ModelDirectory(f.destination).entries()
        let reader = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("reader"), catalog: [f.entry])
        let destination = f.root.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await reader.configureRoot(at: destination)
        let choices = try await reader.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        let selection = try #require(choices.first)
        #expect(selection.requiresIndependentCopy && !selection.supportsOriginal)
        await #expect(throws: (any Error).self) {
            _ = try await reader.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        }
        #expect(await reader.snapshot().records.isEmpty)
        let copy = try await reader.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        let result = try await reader.resolve(copy)
        #expect(try ModelDirectory(result.directory).verify(f.entry.files).count == f.entry.files.count)
        #expect(try ModelDirectory(f.destination).entries() == before)
        #expect(await reader.snapshot().downloads.isEmpty)
        try await reader.shutdown()
    }

    @Test func foreignInstallationsRequireIdleOwnerAndExplicitIndependentCopy() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let original = try await f.library()
        try await original.configureRoot(at: f.destination)
        let local = try await original.registerExisting(at: f.source, catalogID: f.entry.id)
        let managed = try await original.copyExistingToLibrary(local)
        let records = await original.snapshot().records
        let directory = try #require(records.first { $0.id == managed }?.directory)
        let peer = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("peer"), catalog: [f.entry])
        let destination = f.root.appendingPathComponent("new-location")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await peer.configureRoot(at: destination)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await peer.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        }
        try await original.shutdown()
        let before = try ModelDirectory(f.destination).entries()
        await #expect(throws: ModelLibraryError.self) {
            _ = try await peer.registerExisting(at: directory, catalogID: f.entry.id)
        }
        await #expect(throws: ModelLibraryError.self) {
            _ = try await peer.inspectLocalCandidates(at: directory, validatePrepared: nil)
        }
        let choices = try await peer.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        let selected = try #require(choices.first)
        #expect(choices.count == 1)
        #expect(!selected.requiresIndependentCopy && selected.supportsOriginal)
        #expect(selected.directory.path == directory.path)
        #expect(try ModelDirectory(directory).identity == selected.rootIdentity)
        #expect(try await peer.localFileSpace(selected)?.additionalBytes == f.entry.totalBytes)
        var ungranted = selected
        ungranted.foreignSource = nil
        let leafOnly = ungranted
        await #expect(throws: (any Error).self) {
            _ = try await peer.registerLocalFiles(leafOnly, storage: .external, validatePrepared: nil)
        }
        #expect(await peer.snapshot().records.isEmpty)
        let copy = try await peer.registerLocalFiles(selected, storage: .managed, validatePrepared: nil)
        #expect(try await peer.localFileSpace(selected)?.additionalBytes == 0)
        let second = try await peer.registerLocalFiles(selected, storage: .managed, validatePrepared: nil)
        #expect(copy == second && copy != managed)
        let snapshot = await peer.snapshot()
        #expect(snapshot.records.count == 1 && snapshot.downloads.isEmpty)
        #expect(try ModelDirectory(f.destination).entries() == before)
        let file = directory.appendingPathComponent(f.entry.files[0].path)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data([try Data(contentsOf: file)[0] ^ 255]))
        try handle.close()
        await #expect(throws: (any Error).self) {
            _ = try await peer.inspectLocalCandidates(at: f.destination, validatePrepared: nil)
        }
        try FileManager.default.moveItem(at: f.destination, to: f.root.appendingPathComponent("unplugged"))
        let lease = try await peer.acquire(copy)
        #expect(try ModelDirectory(lease.reference.directory).verify(f.entry.files).count == 2)
        await peer.release(lease)
        try await peer.shutdown()
    }

    @Test func missingLocalComponentIsSpecificOnlyForUniqueLayout() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let dependencies = f.entry.files + [ModelFile(path: "README.md", size: 123, sha256: String(repeating: "a", count: 64))]
        func entry(_ id: String) -> ModelCatalogEntry {
            ModelCatalogEntry(id: id, title: id, repository: "fixture/" + id, revision: f.entry.revision,
                              files: dependencies, imageProfile: .flux2Klein)
        }
        let model = entry("first")
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [model, entry("second")])
        do {
            _ = try await library.inspectLocalCandidates(at: f.source, catalogID: model.id, validatePrepared: nil)
            Issue.record("Incomplete installation")
        } catch let problem as ModelLibraryError {
            #expect(problem.presentation.code == "modelManagement.local.missingComponent")
            #expect(problem.presentation.arguments == ["model": model.title, "file": "README.md"])
        }
        do {
            _ = try await library.inspectLocalCandidates(at: f.source, validatePrepared: nil)
            Issue.record("Ambiguous installation")
        } catch let problem as ModelLibraryError {
            #expect(problem.presentation.code == "modelManagement.local.noSupportedModel")
        }
        #expect(await library.snapshot().records.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_VLM_MODEL"] != nil))
    func pinnedIncomplete9BFolderAndWrongDigestAreDistinct() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let origin = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_VLM_MODEL"]))
        let catalog = try ModelCatalog.entries()
        let model = try #require(catalog.first { $0.id == "qwen35-9b-q4" })
        let qa = f.root.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: qa, withIntermediateDirectories: false)
        for item in model.files where item.path != "README.md" {
            try #require(!item.path.contains("/"))
            let source = origin.appendingPathComponent(item.path), dest = qa.appendingPathComponent(item.path)
            try #require(clonefile(source.path, dest.path, 0) == 0)
        }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: catalog)
        do {
            _ = try await library.inspectLocalCandidates(at: qa, validatePrepared: nil)
            Issue.record("Incomplete installation")
        } catch let problem as ModelLibraryError {
            #expect(problem.presentation.code == "modelManagement.local.missingComponent")
            #expect(problem.presentation.arguments == ["model": model.title, "file": "README.md"])
        }
        let missing = try #require(model.files.first { $0.path == "README.md" })
        try Data(repeating: 0, count: Int(missing.size)).write(to: qa.appendingPathComponent(missing.path), options: .withoutOverwriting)
        let matches = try await library.inspectLocalCandidates(at: qa, validatePrepared: nil)
        #expect(matches.map(\.catalogID) == [model.id])
        await #expect(throws: ModelLibraryError.self) { _ = try await library.registerExisting(at: qa, catalogID: model.id) }
        #expect(await library.snapshot().records.allSatisfy { $0.state != .installed })
    }

    private func expectSameVerifiedSource(_ library: ModelLibrary, id: ModelID,
                                          fixture: LibraryFixture, before: ModelRequiredTree? = nil) async throws {
        let resolved = try await library.resolve(id).directory
        let source = try ModelDirectory(fixture.source)
        let actual = try ModelDirectory(resolved)
        let paths = Set(fixture.entry.files.map(\.path))
        let sourceTree = try source.verifyRequired(fixture.entry.files)
        let resolvedTree = try actual.verifyRequired(fixture.entry.files)
        print("source=\(fixture.source.absoluteString) hasDirectoryPath=\(fixture.source.hasDirectoryPath) root=\(source.identity.device):\(source.identity.inode) required=\(sourceTree)")
        print("resolved=\(resolved.absoluteString) hasDirectoryPath=\(resolved.hasDirectoryPath) root=\(actual.identity.device):\(actual.identity.inode) required=\(resolvedTree)")
        #expect(resolved.path == fixture.source.path)
        #expect(actual.identity.sameNode(source.identity))
        #expect(resolvedTree == sourceTree)
        #expect(try actual.requiredTree(paths: paths) == sourceTree)
        if let before { #expect(sourceTree == before) }
    }
    @Test func bundledCatalogMatchesCanonicalBackendManifest() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repo = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let canonical = repo.appendingPathComponent("Backends/MLX/Sources/DMLXBackend/Resources/flux2-klein-model.json")
        let copy = repo.appendingPathComponent("Packages/UI/Sources/DWorkbench/Models/Resources/flux2-klein-model.json")
        #expect(try Data(contentsOf: canonical) == Data(contentsOf: copy))
        let entry = try ModelCatalog.flux2()
        #expect(entry.files.count == 18)
        #expect(entry.totalBytes == 9_426_536_934)
    }

    @Test(arguments: ["status", "range", "length", "missing-length", "encoding", "short"])
    func strictHTTPRangeValidation(mode: String) async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: mode)
        let output = fixture.root.appendingPathComponent("range-output")
        let fd = Darwin.open(output.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        defer { Darwin.close(fd) }
        let transport = URLSessionModelRangeTransport(allowsLocalHTTP: true)
        await #expect(throws: (any Error).self) {
            try await transport.download(.init(url: server.url.appendingPathComponent("weights/payload.bin"), start: 0, end: 4095, total: 4096), to: fd)
        }
        let count = try Data(contentsOf: output).count
        if mode != "short" { #expect(count == 0) }
        else { #expect(count < 4096) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["trickle", "stall"])
    func rangeTimeoutTracksInactivityAndRetriesOnlyTheGap(mode: String) async throws {
        let fixture = try LibraryFixture(payloadBytes: 10 * 65536)
        defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: mode)
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [fixture.entry],
            transport: URLSessionModelRangeTransport(allowsLocalHTTP: true, idleTimeout: 1), sourceBaseURL: server.url)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        if mode == "stall" {
            let stopped = try await waitRecord(library, id: id) { $0.state == .failed }
            #expect(stopped.downloadedBytes == fixture.entry.totalBytes - 9 * 65536)
        }
        let record = try await waitRecord(library, id: id) { $0.state == .installed }
        let task = try #require(await library.snapshot().downloads.first)
        let rows = try server.eventRows().filter { $0["event"] as? String == "start" && $0["path"] as? String == "weights/payload.bin" }
        let offsets = rows.compactMap { $0["start"] as? Int }
        #expect(offsets == (mode == "stall" ? [0, 65536] : [0]))
        #expect(rows.allSatisfy { $0["end"] as? Int == 10 * 65536 - 1 })
        #expect(task.automaticRetries == (mode == "stall" ? 1 : 0))
        #expect(record.downloadedBytes == fixture.entry.totalBytes)
        let url = try #require(record.directory)
        #expect(try ModelDirectory(url).verify(fixture.entry.files).count == 2)
        try await library.shutdown()
    }

    @Test(arguments: ["tagged", "changed-tag", "valid"])
    func cancelledPrefixSurvivesReopenAndRequiresSameStrongTag(mode: String) async throws {
        let fixture = try LibraryFixture(payloadBytes: 3 * 65536)
        defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: "stall")
        var owner: ModelLibrary? = try await fixture.library(server: server)
        try await owner!.configureRoot(at: fixture.destination)
        let task = try await owner!.enqueueDownloads([fixture.entry.id])[0]
        let id = task.resourceID.modelID
        let path = fixture.destination.appendingPathComponent(".d-model-library/Staging/" + id.description + "/Content/weights/payload.bin")
        let config = try #require(fixture.contents["config.json"])
        _ = try await waitRecord(owner!, id: id) { $0.downloadedBytes >= UInt64(config.count) }
        for _ in 0..<500 {
            let size = try? FileManager.default.attributesOfItem(atPath: path.path)[.size] as? NSNumber
            if size?.intValue == 65536 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await owner!.cancelDownload(task.id, keepPartial: true)
        let prefix = try Data(contentsOf: path)
        try #require(prefix.count == 65536)
        let stopped = await owner!.snapshot()
        #expect(stopped.downloads.first?.state == .cancelled)
        #expect(stopped.records.first?.downloadedBytes == fixture.entry.totalBytes - 2 * 65536)
        try await owner!.shutdown()
        owner = nil
        try server.setMode(mode)
        let reopened = try await fixture.library(server: server)
        #expect(await reopened.snapshot().records.first?.downloadedBytes == stopped.records.first?.downloadedBytes)
        try await reopened.resume(id)
        let result = try await waitRecord(reopened, id: id) { [.failed, .installed].contains($0.state) }
        let starts = try server.eventRows().filter { $0["event"] as? String == "start" && $0["path"] as? String == "weights/payload.bin" }
        #expect(starts.compactMap { $0["start"] as? Int } == [0, 65536])
        if mode == "tagged" {
            #expect(result.state == .installed)
            #expect(result.downloadedBytes == fixture.entry.totalBytes)
        } else {
            #expect(result.state == .failed)
            #expect(result.downloadedBytes == stopped.records.first?.downloadedBytes)
            #expect(try Data(contentsOf: path) == prefix)
        }
        try await reopened.shutdown()
    }

    // Opt-in real-time 50,000 B/s test. The loopback peer serves the standard
    // large fixture and independently checks both Range headers and elapsed time.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_DATA01_SLOW_PORT"] != nil))
    func slow50KBMultiRange() async throws {
        let port = try #require(ProcessInfo.processInfo.environment["D_DATA01_SLOW_PORT"].flatMap { UInt16($0) })
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let fixture = try LibraryFixture(large: true)
        defer { fixture.clean() }
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [fixture.entry],
            transport: URLSessionModelRangeTransport(allowsLocalHTTP: true), sourceBaseURL: base)
        try await library.configureRoot(at: fixture.destination)
        let start = ContinuousClock.now
        _ = try await library.enqueueDownloads([fixture.entry.id])
        var snapshot = await library.snapshot()
        var previous: UInt64 = 0
        var sawPartialRange = false
        while snapshot.downloads.first?.state.isTerminal == false,
              snapshot.downloads.first?.automaticRetries == 0,
              start.duration(to: ContinuousClock.now) < .seconds(540) {
            try await Task.sleep(for: .seconds(1))
            snapshot = await library.snapshot()
            let bytes = snapshot.records.first?.downloadedBytes ?? 0
            #expect(bytes >= previous && bytes <= fixture.entry.totalBytes)
            if bytes > 65536 && bytes < 16 * 1024 * 1024 { sawPartialRange = true }
            previous = bytes
        }
        try await library.shutdown()
        let task = try #require(snapshot.downloads.first)
        #expect(task.attempts == 1 && task.automaticRetries == 0)
        try #require(task.state == .completed, "\(task.error ?? "")")
        #expect(start.duration(to: ContinuousClock.now) > .seconds(180))
        #expect(sawPartialRange)
        let installed = try #require(snapshot.records.first)
        #expect(installed.downloadedBytes == fixture.entry.totalBytes)
        let url = try #require(installed.directory)
        #expect(try ModelDirectory(url).verify(fixture.entry.files).count == 2)
        for (path, bytes) in fixture.contents {
            #expect(try Data(contentsOf: url.appendingPathComponent(path)) == bytes)
        }
    }

    @Test func installsVerifiedTreeThenOwnedRemoval() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture)
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        let installed = try await waitRecord(library, id: id) { [.installed, .failed].contains($0.state) }
        #expect(installed.state == .installed, "\(installed.error ?? "")")
        let url = try #require(installed.directory)
        #expect(try ModelDirectory(url).verify(fixture.entry.files).count == 2)
        #expect(try ModelDirectory(url).entries().keys.sorted() == fixture.contents.keys.sorted())
        let pin = try await library.acquire(id)
        await #expect(throws: ModelLibraryError.self) { try await library.remove(id) }
        await library.release(pin)
        try await library.remove(id)
        #expect(await library.snapshot().records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let active = try server.eventRows().compactMap { $0["active"] as? Int }
        #expect(active.max() ?? 0 <= 2)
        try await library.shutdown()
    }

    @Test(arguments: [false, true]) func pauseShutdownReopenAndResumeFromDurableRange(migrateLegacy: Bool) async throws {
        let fixture = try LibraryFixture(large: true); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: "gate")
        var library: ModelLibrary? = try await fixture.library(server: server)
        try await library!.configureRoot(at: fixture.destination)
        let id = try await library!.install(catalogID: fixture.entry.id)
        let config = try #require(fixture.contents["config.json"])
        _ = try await waitRecord(library!, id: id) { $0.downloadedBytes >= 16 * 1024 * 1024 + UInt64(config.count) && $0.state == .downloading }
        let partial = fixture.destination.appendingPathComponent(".d-model-library/Staging/" + id.description + "/Content/weights/payload.bin")
        for _ in 0..<200 {
            let size = (try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.uint64Value ?? 0
            if size > 16 * 1024 * 1024 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect((try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.uint64Value ?? 0 > 16 * 1024 * 1024)
        try await library!.pause(id)
        let paused = try #require(await library!.snapshot().records.first)
        let savedBytes = try #require(try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber).intValue
        #expect(paused.downloadedBytes == UInt64(savedBytes + config.count))
        #expect(paused.state == .paused)
        #expect(paused.downloadedBytes < paused.totalBytes)
        try await library!.shutdown(); library = nil
        if !migrateLegacy {
            let url = fixture.state.appendingPathComponent("index.json")
            let valid = try Data(contentsOf: url)
            var damaged = valid
            let object = try #require(JSONSerialization.jsonObject(with: valid) as? [String: Any])
            let rows = try #require(object["records"] as? [[String: Any]])
            let control = try #require(rows.first?["control"] as? [String: Any])
            let owner = try #require(control["downloadOwner"] as? [String: Any])
            let generation = try #require(owner["generation"] as? String)
            let start = try #require(valid.range(of: Data(#""downloadOwner""#.utf8))).upperBound
            let byte = try #require(valid.range(of: Data(generation.utf8), in: start..<valid.endIndex)).lowerBound
            damaged[byte] = damaged[byte] == 65 ? 66 : 65
            try damaged.write(to: url, options: .atomic)
            await #expect(throws: ModelLibraryError.self) { _ = try await fixture.library(server: server) }
            #expect(try Data(contentsOf: url) == damaged)
            try valid.write(to: url, options: .atomic)
        }
        var legacyBytes: Data?
        if migrateLegacy {
            let path = fixture.state.appendingPathComponent("index.json")
            var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            object["schemaVersion"] = 1; object.removeValue(forKey: "downloads"); object.removeValue(forKey: "queueState")
            var rows = try #require(object["records"] as? [[String: Any]])
            for index in rows.indices {
                rows[index].removeValue(forKey: "control")
                var record = try #require(rows[index]["record"] as? [String: Any]); record.removeValue(forKey: "registrationState"); rows[index]["record"] = record
            }
            object["records"] = rows
            legacyBytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]); try legacyBytes!.write(to: path)
        }
        let reopened = try await fixture.library(server: server)
        if let legacyBytes { #expect(try Data(contentsOf: fixture.state.appendingPathComponent("index.v1.backup.json")) == legacyBytes) }
        #expect(await reopened.snapshot().records.first?.id == id)
        #expect(await reopened.snapshot().records.first?.state == .paused)
        let eventCount = try server.eventRows().filter { $0["event"] as? String == "start" }.count
        try await Task.sleep(for: .milliseconds(150))
        #expect(try server.eventRows().filter { $0["event"] as? String == "start" }.count == eventCount)
        try server.setMode("valid")
        try await reopened.resume(id)
        let finished = try await waitRecord(reopened, id: id) { [.installed, .failed].contains($0.state) }
        #expect(finished.state == .installed, "\(finished.error ?? "")")
        for (path, bytes) in fixture.contents { #expect(try Data(contentsOf: finished.directory!.appendingPathComponent(path)) == bytes) }
        let starts = try server.eventRows().filter { ($0["event"] as? String) == "start" && ($0["path"] as? String) == "weights/payload.bin" }
        #expect(starts.filter { ($0["start"] as? Int) == 0 }.count == 1)
        #expect(starts.compactMap { $0["start"] as? Int } == [0, 16 * 1024 * 1024, savedBytes])
        try await reopened.shutdown()
    }

    @Test func corruptDownloadRequiresRestartThenRecovers() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: "corrupt")
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        let failed = try await waitRecord(library, id: id) { $0.state == .failed }
        #expect(failed.error?.contains("SHA-256") == true)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquire(id) }
        try server.setMode("valid")
        try await library.restart(id)
        let installed = try await waitRecord(library, id: id) { [.installed, .failed].contains($0.state) }
        #expect(installed.state == .installed, "\(installed.error ?? "")")
        try await library.shutdown()
    }

    @Test func failedDownloadCanDiscardOnlyItsStaging() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: "status")
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        _ = try await waitRecord(library, id: id) { $0.state == .failed }
        try await library.remove(id)
        #expect(await library.snapshot().records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent(".d-model-library/Staging/" + id.description).path))
        try await library.shutdown()
    }

    @Test func externalRebindFailureKeepsPriorModelAndUnregisterKeepsFiles() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let bad = fixture.root.appendingPathComponent("bad"); try fixture.writeModel(at: bad)
        try Data(repeating: 0, count: 4096).write(to: bad.appendingPathComponent("weights/payload.bin"))
        await #expect(throws: ModelLibraryError.self) { try await library.rebind(id, to: bad) }
        #expect(try await library.resolve(id).directory.path == fixture.source.path)
        let pin = try await library.acquire(id)
        await #expect(throws: ModelLibraryError.self) { try await library.shutdown() }
        // Failed shutdown restores admission and retains security scope for retry.
        #expect(try await library.resolve(id).directory.path == fixture.source.path)
        await library.release(pin)
        try await library.remove(id)
        #expect(try ModelDirectory(fixture.source).verify(fixture.entry.files).count == 2)
        try await library.shutdown()
    }

    @Test func sameAndMovedRootReuseLockAndIdentity() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        try await library.configureRoot(at: fixture.destination)
        try await library.configureRoot(at: fixture.destination)
        let moved = fixture.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: fixture.destination, to: moved)
        try await library.configureRoot(at: moved)
        #expect(await library.snapshot().rootURL?.path == moved.path)
        try await library.shutdown()
    }

    @Test func copiedRootRejectedWhileSameFilesystemMoveRetainsInstalledModel() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture)
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        #expect(try await waitRecord(library, id: id) { [.installed, .failed].contains($0.state) }.state == .installed)
        let original = try await library.resolve(id)
        let copied = fixture.root.appendingPathComponent("copied")
        try FileManager.default.copyItem(at: fixture.destination, to: copied)
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: copied) }
        #expect(try await library.resolve(id).directory.path == original.directory.path)
        #expect(await library.snapshot().rootURL?.path == fixture.destination.path)
        let copiedModel = copied.appendingPathComponent(".d-model-library/Installations/" + id.description)
        #expect(try ModelDirectory(copiedModel).verify(fixture.entry.files).count == 2)
        let moved = fixture.root.appendingPathComponent("moved-original")
        try FileManager.default.moveItem(at: fixture.destination, to: moved)
        try await library.configureRoot(at: moved)
        #expect(try await library.resolve(id).directory.path.hasPrefix(moved.path + "/"))
        #expect(await library.snapshot().records.first?.availability == .available)
        try await library.shutdown()
    }

    @Test func legacyIndexRejectsCopiedRootAndCanReauthorizeOriginal() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture)
        var library: ModelLibrary? = try await fixture.library(server: server)
        try await library!.configureRoot(at: fixture.destination)
        let id = try await library!.install(catalogID: fixture.entry.id)
        let installed = try await waitRecord(library!, id: id) { [.installed, .failed].contains($0.state) }
        try #require(installed.state == .installed, "Fixture installation failed: \(installed.error ?? "no error details"); HTTP peer: \(server.url)")
        try await library!.shutdown(); library = nil
        let copied = fixture.root.appendingPathComponent("copied")
        try FileManager.default.copyItem(at: fixture.destination, to: copied)
        let indexURL = fixture.state.appendingPathComponent("index.json")
        var index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any])
        index.removeValue(forKey: "rootIdentity")
        index["rootURL"] = copied.absoluteString
        index["rootBookmark"] = try copied.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil).base64EncodedString()
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)
        let reopened = try await fixture.library(server: server)
        #expect(await reopened.checkAvailability().records.first?.availability == .unavailable)
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.resolve(id) }
        try await reopened.configureRoot(at: fixture.destination)
        #expect(try await reopened.resolve(id).directory.path.hasPrefix(fixture.destination.path + "/"))
        #expect(await reopened.snapshot().records.first?.id == id)
        try await reopened.shutdown()
    }

    @Test func reauthorizingMovedPartialLibraryRestoresResumeAvailability() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: "status")
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        _ = try await waitRecord(library, id: id) { $0.state == .failed }
        let moved = fixture.root.appendingPathComponent("moved-original")
        try FileManager.default.moveItem(at: fixture.destination, to: moved)
        #expect(await library.checkAvailability().records.first?.availability == .unavailable)
        try await library.configureRoot(at: moved)
        #expect(await library.snapshot().records.first?.availability == .available)
        try server.setMode("valid")
        try await library.resume(id)
        #expect(try await waitRecord(library, id: id) { [.installed, .failed].contains($0.state) }.state == .installed)
        try await library.shutdown()
    }

    @Test func ownershipAndIdentityGuards() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let old = fixture.root.appendingPathComponent("old")
        try FileManager.default.moveItem(at: fixture.source, to: old)
        try fixture.writeModel(at: fixture.source)
        #expect(await library.checkAvailability().records.first?.availability == .unavailable)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquire(id) }
        let unknownRoot = fixture.destination.appendingPathComponent(".d-model-library/unknown-empty")
        try FileManager.default.createDirectory(at: unknownRoot, withIntermediateDirectories: true)
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: fixture.destination) }
        #expect(FileManager.default.fileExists(atPath: unknownRoot.path))
        try await library.shutdown()
    }

    @Test(arguments: ["symlink", "empty-directory", "extra-file"])
    func externalVerificationIgnoresUnrelatedContent(kind: String) async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let extra = fixture.source.appendingPathComponent("unknown")
        switch kind {
        case "symlink": try FileManager.default.createSymbolicLink(at: extra, withDestinationURL: fixture.source.appendingPathComponent("absent"))
        case "empty-directory": try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        default: try Data("unknown".utf8).write(to: extra)
        }
        let library = try await fixture.library()
        try await library.configureRoot(at: fixture.destination)
        let before = try ModelDirectory(fixture.source).verifyRequired(fixture.entry.files)
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        try await expectSameVerifiedSource(library, id: id, fixture: fixture, before: before)
        try Data("later extra".utf8).write(to: fixture.source.appendingPathComponent("README.md"))
        try await expectSameVerifiedSource(library, id: id, fixture: fixture, before: before)
        var extraStat = stat()
        #expect(lstat(extra.path, &extraStat) == 0)
        let installations = fixture.destination.appendingPathComponent(".d-model-library/Installations")
        #expect(try FileManager.default.contentsOfDirectory(atPath: installations.path).isEmpty)
        try await library.shutdown()
    }

    @Test func requiredLeafHardlinkIsRejected() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        try FileManager.default.linkItem(at: fixture.source.appendingPathComponent("config.json"),
                                         to: fixture.source.appendingPathComponent("other-name"))
        let library = try await fixture.library()
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        }
        try await library.shutdown()
    }

    @Test(arguments: ["missing", "damaged", "symlink", "parent-symlink"])
    func externalRequiredPathsRemainStrict(kind: String) async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let target = fixture.source.appendingPathComponent("weights/payload.bin")
        switch kind {
        case "missing": try FileManager.default.removeItem(at: target)
        case "damaged": try Data(repeating: 0, count: 4096).write(to: target)
        case "symlink":
            try FileManager.default.removeItem(at: target)
            try FileManager.default.createSymbolicLink(at: target,
                withDestinationURL: fixture.root.appendingPathComponent("not-a-model"))
        default:
            let parent = fixture.source.appendingPathComponent("weights")
            let moved = fixture.root.appendingPathComponent("moved-weights")
            try FileManager.default.moveItem(at: parent, to: moved)
            try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        }
        let library = try await fixture.library()
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        }
        #expect(await library.snapshot().records.first?.state == .failed)
        try await library.shutdown()
    }

    // Older indexes can retain the active managed directory with a different
    // trailing slash. Only its own verified root makes that entry redundant.
    @Test(arguments: [true, false])
    func r51RetiredManagedLocationRequiresSameRoot(sameRoot: Bool) async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let directory: URL
        let copyID: ModelID
        do {
            let library = try await f.library()
            try await library.configureRoot(at: f.destination)
            let source = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
            copyID = try await library.copyExistingToLibrary(source)
            directory = try await library.resolve(copyID).directory
            try await library.shutdown()
        }
        let file = f.state.appendingPathComponent("index.json")
        var index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var rows = try #require(index["records"] as? [[String: Any]])
        let managed = try #require(rows.firstIndex { row in
            guard let record = row["record"] as? [String: Any],
                  let url = (record["directory"] as? String).flatMap(URL.init(string:)) else { return false }
            return url.path == directory.path
        })
        let root = try #require(rows[managed]["verifiedRoot"])
        let other = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ModelDirectory(f.source).identity))
        let old = URL(fileURLWithPath: directory.path, isDirectory: !directory.hasDirectoryPath)
        rows[managed]["retiredLocations"] = [["url": old.absoluteString, "root": sameRoot ? root : other]]
        index["records"] = rows
        try JSONSerialization.data(withJSONObject: index).write(to: file, options: .atomic)

        let reopened = try await f.library()
        let reference = ModelReference(directory: directory, revision: f.entry.revision)
        do {
            let lease = try #require(try await reopened.acquireKnownResource(reference))
            #expect(sameRoot && lease.modelID == copyID)
            await reopened.release(lease)
        } catch let error as ModelLibraryError {
            #expect(!sameRoot && error.presentation.code == "model.failure.resourceLocationRetired")
        }
        try await reopened.shutdown()
    }

    @Test func copiedInstallationIsIndependentAndSurvivesReopen() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        var library: ModelLibrary? = try await fixture.library()
        let sourceID = try await library!.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        do {
            _ = try await library!.copyExistingToLibrary(sourceID)
            Issue.record("A missing library location must stop before copying")
        } catch ModelLibraryError.libraryLocationRequired { }
        #expect(await library!.snapshot().records.map(\.id) == [sourceID])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        try await library!.configureRoot(at: fixture.destination)
        let copyID = try await library!.copyExistingToLibrary(sourceID)
        #expect(copyID != sourceID)
        let copied = try await library!.resolve(copyID)
        #expect(copied.directory.path.hasPrefix(fixture.destination.path + "/"))
        #expect(try ModelDirectory(copied.directory).verify(fixture.entry.files).count == fixture.entry.files.count)
        let sourceNode = try ModelDirectory(fixture.source).fileIdentity("config.json")
        let copyNode = try ModelDirectory(copied.directory).fileIdentity("config.json")
        #expect(!sourceNode.sameNode(copyNode))
        try Data("changed".utf8).write(to: fixture.source.appendingPathComponent("config.json"))
        await #expect(throws: ModelLibraryError.self) { _ = try await library!.resolve(sourceID) }
        #expect(try await library!.resolve(copyID).directory == copied.directory)
        try await library!.shutdown(); library = nil
        let reopened = try await fixture.library()
        #expect(try await reopened.resolve(copyID).directory == copied.directory)
        try await reopened.shutdown()
    }

    @Test func copySpaceFailureKeepsReferenceAndCreatesNoManagedRecord() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library(availableBytes: 1)
        try await library.configureRoot(at: fixture.destination)
        let sourceID = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.copyExistingToLibrary(sourceID) }
        #expect(await library.snapshot().records.map(\.id) == [sourceID])
        try await expectSameVerifiedSource(library, id: sourceID, fixture: fixture)
        try await library.shutdown()
    }

    @Test func copyIndexFailureRetainsPublishedContentForSaveOnlyRecovery() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        try await library.configureRoot(at: fixture.destination)
        let sourceID = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let index = fixture.state.appendingPathComponent("index.json")
        let backup = fixture.state.appendingPathComponent("index.backup")
        try FileManager.default.moveItem(at: index, to: backup)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.copyExistingToLibrary(sourceID) }
        #expect(await library.snapshot().records.count == 2)
        let published = fixture.destination.appendingPathComponent(".d-model-library/Installations")
        #expect(try FileManager.default.contentsOfDirectory(atPath: published.path).count == 1)
        try await expectSameVerifiedSource(library, id: sourceID, fixture: fixture)
        try FileManager.default.removeItem(at: index)
        try FileManager.default.moveItem(at: backup, to: index)
        let originalPublished = try FileManager.default.contentsOfDirectory(atPath: published.path)
        let resumed = try await library.copyExistingToLibrary(sourceID)
        #expect(originalPublished == [resumed.description])
        #expect(try FileManager.default.contentsOfDirectory(atPath: published.path) == originalPublished)
        try await library.shutdown()
    }

    @Test func copyIndexAfterRenameFailureRetainsPublishedContentOnReopen() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        var library: ModelLibrary? = try await fixture.library()
        try await library!.configureRoot(at: fixture.destination)
        let sourceID = try await library!.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        do {
            _ = try await library!.copyExistingToLibrary(sourceID, checkpoint: { _ in }, afterIndexRename: {
                throw ModelLibraryError.storage("injected after index rename")
            })
            Issue.record("The injected index sync failure must be reported")
        } catch ModelLibraryError.storage(let reason, _, _) {
            #expect(reason.contains("索引目录同步未确认"))
            #expect(reason.contains("injected after index rename"))
        }
        let records = await library!.snapshot().records
        let copy = try #require(records.first { $0.storage == .managed })
        #expect(records.count == 2)
        let published = try #require(copy.directory)
        #expect(try ModelDirectory(published).verify(fixture.entry.files).count == fixture.entry.files.count)
        let index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.state.appendingPathComponent("index.json"))) as? [String: Any])
        let indexedRecords = try #require(index["records"] as? [[String: Any]])
        #expect(indexedRecords.count == 2)
        #expect(try String(contentsOf: fixture.state.appendingPathComponent("index.json"), encoding: .utf8).contains(copy.id.description))
        try await expectSameVerifiedSource(library!, id: sourceID, fixture: fixture)
        try await library!.shutdown(); library = nil
        let reopened = try await fixture.library()
        #expect(await reopened.snapshot().records.count == 2)
        #expect(try await reopened.resolve(copy.id).directory.path == published.path)
        #expect(try ModelDirectory(published).verify(fixture.entry.files).count == fixture.entry.files.count)
        try await reopened.shutdown()
    }

    @Test func legacyNestedExternalDirectoryMapMigratesOnlyAfterVerifiedLeaves() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        var library: ModelLibrary? = try await fixture.library()
        let id = try await library!.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        try await library!.shutdown(); library = nil
        let indexURL = fixture.state.appendingPathComponent("index.json")
        func emptyDirectoryMap() throws {
            var index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any])
            var records = try #require(index["records"] as? [[String: Any]])
            records[0]["verifiedDirectories"] = [String: Any]()
            index["records"] = records
            try JSONSerialization.data(withJSONObject: index, options: [.sortedKeys]).write(to: indexURL)
        }
        try emptyDirectoryMap()
        library = try await fixture.library()
        try await expectSameVerifiedSource(library!, id: id, fixture: fixture)
        let migrated = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any])
        let records = try #require(migrated["records"] as? [[String: Any]])
        let directories = try #require(records[0]["verifiedDirectories"] as? [String: Any])
        #expect(Set(directories.keys) == ["weights"])
        try await library!.shutdown(); library = nil
        try emptyDirectoryMap()
        try Data(repeating: 0, count: fixture.contents["weights/payload.bin"]!.count)
            .write(to: fixture.source.appendingPathComponent("weights/payload.bin"))
        let damaged = try await fixture.library()
        await #expect(throws: ModelLibraryError.self) { _ = try await damaged.resolve(id) }
        #expect(await damaged.snapshot().records.first?.activeLeaseCount == 0)
        try await damaged.shutdown()
    }

    @Test func rawBackupLeasePinsExternalRecordAndErrorsLeaveNoLease() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let raw = ModelCatalogEntry(id: "raw-fixture", title: "raw fixture", repository: fixture.entry.repository,
            revision: fixture.entry.revision, files: fixture.entry.files, preparation: .required)
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [raw])
        let id = try await library.registerExisting(at: fixture.source, catalogID: raw.id)
        #expect(await library.snapshot().records.first?.state == .preparationRequired)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquire(id) }
        let lease = try await library.acquireForBackup(id)
        #expect(lease.reference.directory.path == fixture.source.path)
        #expect(await library.snapshot().records.first?.activeLeaseCount == 1)
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        let candidate = fixture.root.appendingPathComponent("candidate")
        try fixture.writeModel(at: candidate)
        await #expect(throws: ModelLibraryError.self) { try await library.rebind(id, to: candidate) }
        await #expect(throws: ModelLibraryError.self) { try await library.remove(id) }
        await library.release(lease)
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        try await library.rebind(id, to: candidate)
        // Moving a raw resource does not make it inference-ready. Its backup
        // lease must nevertheless resolve the verified new directory.
        await #expect(throws: ModelLibraryError.self) { _ = try await library.resolve(id) }
        let movedLease = try await library.acquireForBackup(id)
        #expect(movedLease.reference.directory.path == candidate.path)
        await library.release(movedLease)
        try await library.remove(id)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquireForBackup(id) }
        #expect(await library.snapshot().records.isEmpty)
        try await library.shutdown()
    }

    @Test func projectBackupIncludesSelectedRawModelWithoutMakingItRunnable() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let raw = ModelCatalogEntry(id: "raw-backup-fixture", title: "raw fixture", repository: fixture.entry.repository,
            revision: fixture.entry.revision, files: fixture.entry.files, preparation: .required)
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [raw])
        let id = try await library.registerExisting(at: fixture.source, catalogID: raw.id)
        let store = try await ProjectStore.create(at: fixture.root.appendingPathComponent("Work.dproject"), name: "Raw backup")
        let destination = fixture.root.appendingPathComponent("Selected.dbackup")
        let receipt = try await store.createBackup(at: destination, modelLibrary: library, includingModels: [id])
        #expect(receipt.complete)
        for (path, bytes) in fixture.contents {
            #expect(try Data(contentsOf: destination.appendingPathComponent("Models/" + id.description + "/" + path)) == bytes)
        }
        #expect(await library.snapshot().records.first?.state == .preparationRequired)
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquire(id) }
        await #expect(throws: (any Error).self) {
            _ = try await store.createBackup(at: destination, modelLibrary: library, includingModels: [id])
        }
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        try await store.close(); try await library.shutdown()
    }

    @Test func failedVerificationCannotAcquireBackupLease() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        try Data(repeating: 0, count: fixture.contents["weights/payload.bin"]!.count)
            .write(to: fixture.source.appendingPathComponent("weights/payload.bin"))
        let library = try await fixture.library()
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        }
        let record = try #require(await library.snapshot().records.first)
        #expect(record.state == .failed)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquireForBackup(record.id) }
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        try await library.shutdown()
    }

    @Test func interruptedDownloadCannotAcquireBackupLease() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        var library: ModelLibrary? = try await fixture.library()
        let id = try await library!.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        try await library!.shutdown(); library = nil
        let indexURL = fixture.state.appendingPathComponent("index.json")
        var index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any])
        var records = try #require(index["records"] as? [[String: Any]])
        var record = try #require(records[0]["record"] as? [String: Any])
        record["state"] = "downloading"
        records[0]["record"] = record; index["records"] = records
        try JSONSerialization.data(withJSONObject: index, options: [.sortedKeys]).write(to: indexURL)
        let reopened = try await fixture.library()
        #expect(await reopened.snapshot().records.first?.state == .paused)
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.acquireForBackup(id) }
        #expect(await reopened.snapshot().records.first?.activeLeaseCount == 0)
        try await reopened.shutdown()
    }

    @Test func copyCancellationAfterFirstWriteRemovesOnlyItsStage() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        try await library.configureRoot(at: fixture.destination)
        let sourceID = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        await #expect(throws: CancellationError.self) {
            _ = try await library.copyExistingToLibrary(sourceID, checkpoint: { bytes in
                if bytes > 0 { throw CancellationError() }
            })
        }
        #expect(await library.snapshot().records.map(\.id) == [sourceID])
        let managed = fixture.destination.appendingPathComponent(".d-model-library")
        #expect(try FileManager.default.contentsOfDirectory(atPath: managed.appendingPathComponent("Installations").path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: managed.appendingPathComponent("Staging").path).isEmpty)
        try await expectSameVerifiedSource(library, id: sourceID, fixture: fixture)
        try await library.shutdown()
    }

    @Test func sourceChangeDuringCopyCannotPublishManagedInstallation() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        try await library.configureRoot(at: fixture.destination)
        let sourceID = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let sourceConfig = fixture.source.appendingPathComponent("config.json")
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.copyExistingToLibrary(sourceID, checkpoint: { bytes in
                if bytes > 0 { try Data("source changed".utf8).write(to: sourceConfig) }
            })
        }
        #expect(await library.snapshot().records.map(\.id) == [sourceID])
        let installations = fixture.destination.appendingPathComponent(".d-model-library/Installations")
        #expect(try FileManager.default.contentsOfDirectory(atPath: installations.path).isEmpty)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.resolve(sourceID) }
        try await library.shutdown()
    }

    @Test func insufficientSpaceCreatesNoInstallationRecord() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library(availableBytes: 1)
        try await library.configureRoot(at: fixture.destination)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.install(catalogID: fixture.entry.id) }
        #expect(await library.snapshot().records.isEmpty)
        try await library.shutdown()
    }

    @Test func resumedDownloadKeepsTypedSpaceFailureAcrossColdRead() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        var library: ModelLibrary? = try await fixture.library()
        try await library!.configureRoot(at: fixture.destination)
        let task = try await library!.enqueueDownloads([fixture.entry.id], startIfIdle: false)[0]
        try await library!.shutdown(); library = nil
        library = try await fixture.library(availableBytes: 1)
        try await library!.resumeQueue()
        let failed = try await waitRecord(library!, id: task.resourceID.modelID) { $0.state == .failed }
        let snapshot = await library!.snapshot()
        let saved = try #require(snapshot.downloads.first)
        let failure = try #require(saved.spaceFailure)
        #expect(failure.required == fixture.entry.totalBytes + 64 * 1024 * 1024 && failure.available == 1)
        #expect(saved.firstSpaceFailure == failure && failed.spaceFailure == failure)
        #expect(saved.error == saved.firstError && saved.error == failed.error)
        #expect(failed.downloadedBytes == 0 && saved.state == .failed)
        try await library!.shutdown(); library = nil
        let reopened = try await fixture.library()
        let cold = try #require(await reopened.snapshot().downloads.first)
        #expect(cold.id == saved.id && cold.error == saved.error && cold.spaceFailure == failure && cold.firstSpaceFailure == failure)
        var cleared = cold; cleared.error = nil
        #expect(cleared.spaceFailure == nil && cleared.firstSpaceFailure == failure)
        let bytes = try JSONEncoder().encode(cold)
        var legacy = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        legacy.removeValue(forKey: "spaceFailure"); legacy.removeValue(forKey: "firstSpaceFailure")
        let old = try JSONDecoder().decode(ModelDownloadTask.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.spaceFailure == nil && old.firstSpaceFailure == nil && old.error == cold.error)
        try await reopened.shutdown()
    }

    @Test func secondStateOwnerRejected() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        await #expect(throws: ModelLibraryError.self) { _ = try await fixture.library() }
        try await library.shutdown()
    }

    @Test func registrationPauseIsTypedAndCanResumeFullVerification() async throws {
        let fixture = try LibraryFixture(payloadBytes: 128 * 1024 * 1024); defer { fixture.clean() }
        let library = try await fixture.library()
        let registration = Task { try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id) }
        var candidate: ModelID?
        for _ in 0..<1000 {
            if let record = await library.snapshot().records.first { candidate = record.id; break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let id = try #require(candidate)
        try await library.pause(id)
        do { _ = try await registration.value; Issue.record("Registration should report its requested pause") }
        catch ModelLibraryError.operationPaused { }
        #expect(await library.snapshot().records.first?.state == .paused)
        try await library.resume(id)
        #expect(try await waitRecord(library, id: id) { [.installed, .failed].contains($0.state) }.state == .installed)
        try await library.shutdown()
    }

    @Test func rebindIndexFailureRestoresAdmissionAndOriginalLocation() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let candidate = fixture.root.appendingPathComponent("candidate"); try fixture.writeModel(at: candidate)
        let index = fixture.state.appendingPathComponent("index.json"), backup = fixture.state.appendingPathComponent("index.backup")
        try FileManager.default.moveItem(at: index, to: backup)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        await #expect(throws: ModelLibraryError.self) { try await library.rebind(id, to: candidate) }
        #expect(await library.snapshot().records.first?.state == .installed)
        #expect(try await library.resolve(id).directory.path == fixture.source.path)
        try FileManager.default.removeItem(at: index); try FileManager.default.moveItem(at: backup, to: index)
        try await library.shutdown()
    }

    @Test func finalRebindIndexFailureRetainsVerifiedOriginal() async throws {
        let fixture = try LibraryFixture(payloadBytes: 128 * 1024 * 1024); defer { fixture.clean() }
        let library = try await fixture.library()
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let candidate = fixture.root.appendingPathComponent("candidate"); try fixture.writeModel(at: candidate)
        let rebinding = Task { try await library.rebind(id, to: candidate) }
        _ = try await waitRecord(library, id: id) { $0.state == .verifying }
        let index = fixture.state.appendingPathComponent("index.json"), backup = fixture.state.appendingPathComponent("index.backup")
        try FileManager.default.moveItem(at: index, to: backup)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        await #expect(throws: ModelLibraryError.self) { try await rebinding.value }
        #expect(await library.snapshot().records.first?.state == .installed)
        #expect(try await library.resolve(id).directory.path == fixture.source.path)
        try FileManager.default.removeItem(at: index); try FileManager.default.moveItem(at: backup, to: index)
        try await library.shutdown()
    }

    @Test func rootPersistenceFailureRetainsPreviousRoot() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        try await library.configureRoot(at: fixture.destination)
        let candidate = fixture.root.appendingPathComponent("candidate")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
        let index = fixture.state.appendingPathComponent("index.json"), backup = fixture.state.appendingPathComponent("index.backup")
        try FileManager.default.moveItem(at: index, to: backup)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: candidate) }
        #expect(await library.snapshot().rootURL?.path == fixture.destination.path)
        try FileManager.default.removeItem(at: index); try FileManager.default.moveItem(at: backup, to: index)
        try await library.configureRoot(at: fixture.destination)
        try await library.shutdown()
    }

    @Test func repeatedRemovalNeverForgetsChangedPublishedFiles() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture)
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        let installed = try await waitRecord(library, id: id) { [.installed, .failed].contains($0.state) }
        let url = try #require(installed.directory)
        try Data(repeating: 1, count: 4096).write(to: url.appendingPathComponent("weights/payload.bin"))
        for _ in 0..<2 {
            await #expect(throws: ModelLibraryError.self) { try await library.remove(id) }
            #expect(await library.snapshot().records.first?.id == id)
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("weights/payload.bin").path))
        }
        await #expect(throws: ModelLibraryError.self) { try await library.restart(id) }
        #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("weights/payload.bin").path))
        try await library.shutdown()
    }

    @Test func existingPublicationIsNeverOverwrittenOrForgotten() async throws {
        let fixture = try LibraryFixture(large: true); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: "slow")
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        _ = try await waitRecord(library, id: id) { $0.state == .downloading }
        let unknown = fixture.destination.appendingPathComponent(".d-model-library/Installations/" + id.description)
        try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
        let marker = unknown.appendingPathComponent("user-file")
        try Data("preserve".utf8).write(to: marker)
        _ = try await waitRecord(library, id: id) { $0.state == .failed }
        await #expect(throws: ModelLibraryError.self) { try await library.remove(id) }
        #expect(await library.snapshot().records.first?.id == id)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "preserve")
        try await library.shutdown()
    }

    @Test func restartAndRemovalRejectHardlinkedStaging() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let server = try await LoopbackServer(fixture, mode: "status")
        let library = try await fixture.library(server: server)
        try await library.configureRoot(at: fixture.destination)
        let id = try await library.install(catalogID: fixture.entry.id)
        _ = try await waitRecord(library, id: id) { $0.state == .failed }
        let partial = fixture.destination.appendingPathComponent(".d-model-library/Staging/" + id.description + "/Content/config.json")
        let outside = fixture.root.appendingPathComponent("outside-link")
        try FileManager.default.linkItem(at: partial, to: outside)
        await #expect(throws: ModelLibraryError.self) { try await library.restart(id) }
        await #expect(throws: ModelLibraryError.self) { try await library.remove(id) }
        #expect(FileManager.default.fileExists(atPath: outside.path))
        #expect(FileManager.default.fileExists(atPath: partial.path))
        try await library.shutdown()
    }

    @Test(arguments: ["../escape", "/absolute", "x//y", "x/./y", "x\\y"])
    func rejectsCatalogPathEscapes(path: String) async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let entry = ModelCatalogEntry(id: "bad", title: "bad", repository: "fixture/model", revision: fixture.entry.revision,
            files: [.init(path: path, size: 1, sha256: String(repeating: "0", count: 64))], imageProfile: .flux2Klein)
        await #expect(throws: ModelLibraryError.self) { _ = try await ModelLibrary(stateDirectory: fixture.state, catalog: [entry]) }
    }
}

extension ModelLibraryTests {
    @Test func unsafeLinkedFileIsNotMisreportedFromStaleErrno() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let file = fixture.source.appendingPathComponent("weights/payload.bin")
        try FileManager.default.linkItem(at: file, to: fixture.root.appendingPathComponent("second-link"))
        let fd = Darwin.open(file.path, O_RDONLY); try #require(fd >= 0)
        defer { Darwin.close(fd) }
        errno = ENOENT
        do { _ = try ModelDirectory.identity(fd, regular: true); Issue.record("Hardlink must be rejected") }
        catch { guard case ModelLibraryError.unsafePath = error else { Issue.record("Stale errno changed the meaning: \(error)"); return } }
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquire(id) }
        #expect(await library.snapshot().records.first?.locationIssue == .recordChanged)
        try await library.shutdown()
    }
    @Test func admissionFailurePublishesMissingLeafWithoutAViewRefresh() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        try await library.configureRoot(at: fixture.destination)
        let original = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let copy = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id, storage: .managed)
        let other = try #require(await library.snapshot().records.first { $0.id == copy })
        var events = await library.changes().makeAsyncIterator()
        _ = await events.next()
        let before = await library.availabilityCheckCount
        try FileManager.default.removeItem(at: fixture.source.appendingPathComponent("weights/payload.bin"))
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquire(original) }
        let changed = try #require(await events.next())
        let failed = try #require(changed.records.first { $0.id == original })
        #expect(failed.availability == .unavailable && failed.locationIssue == .missingFiles && failed.activeLeaseCount == 0)
        #expect(changed.records.first { $0.id == copy } == other)
        #expect(await library.availabilityCheckCount == before + 1)
        let lease = try await library.acquire(copy)
        await library.release(lease)
        #expect(await library.availabilityCheckCount == before + 1, "Successful admission adds no display scan")
        try fixture.writeModel(at: fixture.source)
        try await library.reverifyResource(.init(rawValue: original.rawValue))
        let recovered = try #require(await library.snapshot().records.first { $0.id == original })
        #expect(recovered.availability == .available && recovered.locationIssue == nil)
        #expect(recovered.registrationState == .registered)
        let restored = try await library.acquire(original)
        await library.release(restored)
        try await library.shutdown()
    }
    @Test func memorySnapshotDoesNotInspectFilesButExplicitCheckAndAdmissionDo() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let before = await library.availabilityCheckCount
        let source = fixture.source.appendingPathComponent("weights/payload.bin")
        try Data(repeating: 0xFF, count: 17).write(to: source)
        for _ in 0..<20 { _ = await library.snapshot() }
        #expect(await library.availabilityCheckCount == before)
        #expect(await library.snapshot().records.first?.availability == .available)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquire(id) }
        #expect(await library.checkAvailability(ids: [id]).records.first?.availability == .unavailable)
        try await library.shutdown()
    }
    @Test func concurrentAvailabilityRequestsShareOnePassAndKeepTheirUnion() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await fixture.library()
        let id = try await library.registerExisting(at: fixture.source, catalogID: fixture.entry.id)
        let before = await library.availabilityCheckCount
        let empty = await library.checkAvailability(ids: [])
        #expect(empty == (await library.snapshot()))
        #expect(await library.availabilityCheckCount == before)
        async let first = library.checkAvailability(ids: [])
        async let second = library.checkAvailability(ids: [id])
        let (a,b) = await (first, second)
        #expect(a == b)
        #expect(await library.availabilityCheckCount == before + 1)
        try await library.shutdown()
    }
}

extension ModelLibraryTests {
    @Test func failurePresentationRoundTripKeepsTypedReasonAndLegacyIdentity() throws {
        let failure = ModelLibraryError.integrity("原始诊断", presentationCode: "model.failure.modelFileIdentityMismatch", arguments: ["path": "weights.bin"])
        var record = ModelRecord(id: .init(), catalogID: "exact", revision: "original", storage: .external,
            state: .failed, availability: .unavailable, downloadedBytes: 5, totalBytes: 5,
            error: nil, directory: nil, activeLeaseCount: 0)
        record.retainFailure(failure)
        #expect(record.error == "原始诊断")
        #expect(record.errorCode == "model.failure.modelFileIdentityMismatch" && record.errorArguments == ["path": "weights.bin"])
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(ModelRecord.self, from: data) == record)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "errorCode"); legacy.removeValue(forKey: "errorArguments")
        let old = try JSONDecoder().decode(ModelRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.id == record.id && old.revision == record.revision && old.error == record.error && old.errorCode == nil)
        record.error = "replacement diagnostic"
        #expect(record.errorCode == nil && record.errorArguments == nil)
        if case .integrity(let raw, _, _) = failure { #expect(raw == "原始诊断") }
        else { Issue.record("Presentation changed the failure classification") }
        var task = ModelDownloadTask(resourceID: .init(rawValue: record.id.rawValue), catalogID: "exact", recipeIdentity: "recipe", postAction: .register)
        task.error = "latest"; task.errorCode = "model.failure.download"; task.errorArguments = ["attempt": "2"]
        task.firstError = "first"; task.firstErrorCode = "model.failure.temporaryServer"; task.firstErrorArguments = ["status": "503"]
        task.postActionError = "post"; task.postActionErrorCode = "model.failure.storage"
        let cold = try JSONDecoder().decode(ModelDownloadTask.self, from: JSONEncoder().encode(task))
        #expect(cold == task)
        task.postActionError = nil
        #expect(task.postActionErrorCode == nil && task.firstErrorCode == cold.firstErrorCode && task.errorCode == cold.errorCode)
        #expect(task.id == cold.id && task.attemptID == cold.attemptID && task.generation == cold.generation)
    }
}

extension LibraryFixture {
    var r51ReaderState: URL { root.appendingPathComponent("reader") }

    func r51InstallForeignSource() async throws {
        let owner = try await library()
        try await owner.configureRoot(at: destination)
        _ = try await owner.registerExisting(at: source, catalogID: entry.id, storage: .managed)
        try await owner.shutdown()
    }

    func r51OpenReader() async throws -> ModelLibrary {
        try await ModelLibrary(stateDirectory: r51ReaderState, catalog: [entry])
    }

    func r51RegisterForeign(in reader: ModelLibrary) async throws -> ModelID {
        let choices = try await reader.inspectLocalCandidates(at: destination, validatePrepared: nil)
        let selection = try #require(choices.first)
        return try await reader.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
    }

    func r51ExpireForeignGrant(scenario: String) async throws -> (ModelID, ModelReference) {
        let id: ModelID
        let original: ModelReference
        do {
            let reader = try await r51OpenReader()
            id = try await r51RegisterForeign(in: reader)
            let lease = try await reader.acquire(id)
            original = lease.reference
            await reader.release(lease)
            try await reader.shutdown()
        }
        // Simulate loss of the old capability in the reader's index only.
        // A device-number change must apply to every pinned node together.
        let index = r51ReaderState.appendingPathComponent("index.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var rows = try #require(json["records"] as? [[String: Any]])
        var grant = try #require(rows[0]["foreignGrant"] as? [String: Any])
        grant["bookmark"] = Data("expired".utf8).base64EncodedString()
        if scenario == "expired" {
            grant.removeValue(forKey: "volumeUUID") // pre-volume grant
        } else {
            _ = try #require(grant["volumeUUID"] as? String)
            if scenario == "differentVolume" { grant["volumeUUID"] = UUID().uuidString }
        }
        rows[0]["foreignGrant"] = grant
        func changedDevice(_ value: Any) -> Any {
            guard var object = value as? [String: Any] else { return value }
            if let device = object["device"] as? Int { object["device"] = device + 1 }
            return object.mapValues(changedDevice)
        }
        if scenario != "expired" { rows[0] = rows[0].mapValues(changedDevice) }
        json["records"] = rows
        try JSONSerialization.data(withJSONObject: json).write(to: index, options: .atomic)
        return (id, original)
    }
}
