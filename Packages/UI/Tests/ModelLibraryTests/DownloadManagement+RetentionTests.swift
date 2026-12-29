import DTestSupport
import CryptoKit
import Darwin
import DInference
import Foundation
import Synchronization
import Testing
@testable import DWorkbench

extension DownloadManagementTests {
    @Test func remountedManagedModelRequiresExplicitRootAndFullVerification() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await library(f, transport: transfer)
        try await owner!.configureRoot(at: f.destination)
        let task = try await owner!.enqueueDownloads([f.entry.id], postAction: .register)[0]
        let done = try await wait(owner!) { $0.downloads.first?.state == .completed }
        let requests = await transfer.requests
        try await owner!.shutdown(); owner = nil
        try simulateRemountedIndex(f)
        owner = try await library(f, transport: transfer)
        #expect(await owner!.checkAvailability().resources.first?.record.availability == .unavailable)
        await #expect(throws: ModelLibraryError.self) { _ = try await owner!.resolve(task.resourceID.modelID) }
        try await owner!.configureRoot(at: f.destination)
        #expect(await owner!.snapshot().resources.first?.record.availability == .unavailable)
        await #expect(throws: ModelLibraryError.self) { _ = try await owner!.resolve(task.resourceID.modelID) }
        try await owner!.reverifyResource(task.resourceID)
        _ = try await owner!.resolve(task.resourceID.modelID)
        #expect(await owner!.snapshot().downloads == done.downloads)
        #expect(await owner!.snapshot().resources.first?.record.registrationState == .registered)
        #expect(await transfer.requests == requests)
        try await owner!.shutdown(); owner = nil
        owner = try await library(f, transport: transfer)
        _ = try await owner!.resolve(task.resourceID.modelID)
        #expect(await owner!.snapshot().downloads == done.downloads)
        try await owner!.shutdown()
    }

    @Test(arguments: ["wrong-volume", "copied-root", "replaced-installation", "changed-file", "missing-volume"])
    func remountRecoveryRejectsUnprovenIdentity(kind: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await library(f, transport: transfer)
        try await owner!.configureRoot(at: f.destination)
        let task = try await owner!.enqueueDownloads([f.entry.id], postAction: .register)[0]
        let done = try await wait(owner!) { $0.downloads.first?.state == .completed }
        try await owner!.shutdown(); owner = nil
        try simulateRemountedIndex(f, volume: kind == "wrong-volume" ? UUID().uuidString : nil)
        if kind == "missing-volume" {
            let url = f.state.appendingPathComponent("index.json")
            var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            json.removeValue(forKey: "rootBookmark")
            try JSONSerialization.data(withJSONObject: json).write(to: url)
        }
        var selected = f.destination
        if kind == "copied-root" {
            selected = f.root.appendingPathComponent("copied")
            try FileManager.default.copyItem(at: f.destination, to: selected)
        }
        let installed = f.destination.appendingPathComponent(".d-model-library/Installations/" + task.resourceID.modelID.description)
        if kind == "replaced-installation" {
            try FileManager.default.moveItem(at: installed, to: f.root.appendingPathComponent("original"))
            try f.writeModel(at: installed)
        }
        if kind == "changed-file" {
            try Data("changed".utf8).write(to: installed.appendingPathComponent("config.json"))
        }
        owner = try await library(f, transport: transfer)
        if ["wrong-volume", "copied-root", "missing-volume"].contains(kind) {
            await #expect(throws: ModelLibraryError.self) { try await owner!.configureRoot(at: selected) }
        } else {
            try await owner!.configureRoot(at: selected)
            await #expect(throws: ModelLibraryError.self) { try await owner!.reverifyResource(task.resourceID) }
        }
        await #expect(throws: ModelLibraryError.self) { _ = try await owner!.resolve(task.resourceID.modelID) }
        #expect(await owner!.snapshot().downloads == done.downloads)
        #expect(await owner!.snapshot().resources.first?.record.registrationState == .registered)
        try await owner!.shutdown()
    }

    @Test func r5MixedDeletionReceiptsCannotCrossInstallations() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transport = FixtureTransfer(f.contents)
        let catalog = [entry(f, id: "first"), entry(f, id: "second")]
        let resources: [ModelResource]
        do {
            let library = try await self.library(f, transport: transport, catalog: catalog, fault: fault)
            try await library.configureRoot(at: f.destination)
            _ = try await library.enqueueDownloads(["first", "second"], postAction: .register)
            resources = try await wait(library) { $0.downloads.count == 2 && $0.downloads.allSatisfy { $0.state == .completed } }.resources
            try #require(resources.count == 2)
            for item in resources {
                fault.arm("deleteIntent.afterRename")
                await #expect(throws: (any Error).self) { try await library.deleteOwnedCopy(item.id) }
                fault.clear()
            }
            try await library.shutdown()
        }
        let url = f.state.appendingPathComponent("index.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var rows = try #require(json["records"] as? [[String: Any]])
        rows[0]["deletion"] = try #require(rows[1]["deletion"])
        json["records"] = rows
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: url, options: .atomic)
        let reopened = try await self.library(f, transport: transport, catalog: catalog, fault: fault)
        await #expect(throws: ModelLibraryError.self) { try await reopened.deleteOwnedCopy(resources[0].id) }
        for resource in resources {
            let directory = try ModelDirectory(try #require(resource.record.directory))
            #expect(try directory.verify(f.entry.files).count == 2)
        }
        try await reopened.shutdown()
    }

    @Test func externalRebindPreservesRevocationAndExplicitRegistrationRestoresIt() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        let id = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        try await library.unregister(id)
        try await library.rebind(id, to: f.source)
        #expect(await library.snapshot().records[0].registrationState == .unregistered)
        #expect(try await library.registerExisting(at: f.source, catalogID: f.entry.id) == id)
        let lease = try await library.acquire(id)
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        await library.release(lease)
        await #expect(throws: ModelLibraryError.self) { try await library.deleteOwnedCopy(.init(rawValue: id.rawValue)) }
        try await library.shutdown()
    }

    // Opt-in only. An external driver exclusively owns both small APFS images
    // and swaps them at the same mount point between reader lifetimes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_R51_SWAP_ROOT"] != nil))
    func r51MountedVolumesReuseTheSamePath() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_R51_SWAP_ROOT"]))
        let mount = URL(fileURLWithPath: "/Volumes/D-R51-TEST")
        let fixture = try LibraryFixture()
        defer { fixture.clean() }
        try await fixture.r51InstallForeignSource()
        func register(_ reader: ModelLibrary, phase: String) async throws -> (ModelID, ModelReference, String) {
            let ready = root.appendingPathComponent(phase + ".mounted")
            try await waitForTestState(.milliseconds(60000), poll: .milliseconds(100), onTimeout: { Issue.record($0) }) { FileManager.default.fileExists(atPath: ready.path) }
            var current = URL(fileURLWithPath: mount.path)
            current.removeAllCachedResourceValues()
            let volume = try #require(try current.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
            print("r51 observed fresh UUID", phase, volume)
            try #require(try String(contentsOf: ready, encoding: .utf8) == volume)
            let choices = try await reader.inspectLocalCandidates(at: current, validatePrepared: nil)
            let id = try await reader.registerLocalFiles(#require(choices.first), storage: .external, validatePrepared: nil)
            let lease = try await reader.acquire(id)
            let node = try ModelDirectory(lease.reference.directory).identity
            print("r51 volume \(phase) \(volume) installation \(id) file \(node)")
            await reader.release(lease)
            return (id, lease.reference, volume)
        }
        try Data(fixture.destination.path.utf8).write(to: root.appendingPathComponent("source"), options: .atomic)
        let a: (ModelID, ModelReference, String)
        do {
            let reader = try await fixture.r51OpenReader()
            a = try await register(reader, phase: "A")
            try await reader.shutdown()
        }
        try Data().write(to: root.appendingPathComponent("release-A"), options: .atomic)
        let ready = root.appendingPathComponent("B.mounted")
        try await waitForTestState(.milliseconds(60000), poll: .milliseconds(100), onTimeout: { Issue.record($0) }) { FileManager.default.fileExists(atPath: ready.path) }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        let reader = try await fixture.r51OpenReader()
        let b = try await register(reader, phase: "B")
        try #require(a.2 != b.2 && a.0 != b.0)
        try #require(a.1.directory.path == b.1.directory.path && a.1.revision == b.1.revision)
        let base = FixtureInferenceEngine()
        let engine = ModelLibraryInferenceEngine(base: base, library: reader)
        try await r51ExpectRejected(a.1, by: engine, base: base, scenario: "previous disk")
        try await r51ExpectRejected(.init(directory: a.1.directory, revision: a.1.revision),
            by: engine, base: base, scenario: "two identical paths")
        let run = try await engine.submit(.init(model: b.1, input: .text(.init(prompt: "fixture"))), backendID: "fixture")
        #expect(await base.submissions == 1)
        #expect(await base.requests.first?.model.installationID == b.0.rawValue)
        let during = await reader.snapshot()
        #expect(during.downloads.isEmpty && during.records.count == 2)
        #expect(during.records.first { $0.id == b.0 }?.activeLeaseCount == 1)
        #expect(during.records.first { $0.id == a.0 }?.activeLeaseCount == 0)
        await base.finish(.cancelled)
        #expect(await run.outcome() == .cancelled)
        #expect(await reader.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        try await reader.shutdown()
    }

    @Test(arguments: ["fresh", "aFirst", "bFirst"])
    func r51ForeignSubmissionPinsSelectedInstallation(order: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        try await f.r51InstallForeignSource()
        let (a, original) = try await f.r51ExpireForeignGrant(scenario: "differentVolume")
        var initial: ModelLibrary? = try await f.r51OpenReader()
        let b = try await f.r51RegisterForeign(in: #require(initial))
        try #require(a != b)
        let lease = try await #require(initial).acquire(b)
        let request = InferenceRequest(model: lease.reference, input: .image(.init(
            prompt: "fixture", width: 512, height: 512, steps: 4, guidanceScale: 1, seed: 1)))
        await initial?.release(lease)
        #expect(original.directory.path == lease.reference.directory.path)
        #expect(original.revision == lease.reference.revision)
        #expect(original != lease.reference)
        let reader: ModelLibrary
        if order == "fresh" {
            reader = try #require(initial)
        } else {
            try await initial?.shutdown()
            initial = nil
            try r51OrderReader(f, first: order == "aFirst" ? a : b, second: order == "aFirst" ? b : a)
            reader = try await f.r51OpenReader()
            let reopened = try await reader.acquire(b)
            #expect(reopened.reference == lease.reference)
            await reader.release(reopened)
        }
        let lock = try ModelDirectory(f.destination).openFile(".d-model-library/library.lock", writing: true)
        defer { Darwin.close(lock) }
        let base = FixtureInferenceEngine()
        let engine = ModelLibraryInferenceEngine(base: base, library: reader)
        let run = try await engine.submit(request, backendID: "fixture")
        #expect(await base.submissions == 1)
        #expect(await base.requests.first?.model == lease.reference)
        #expect(await run.executionRecord()?.model.installationID == b.rawValue)
        let held = await reader.snapshot()
        #expect(held.records.first { $0.id == a }?.activeLeaseCount == 0)
        #expect(held.records.first { $0.id == b }?.activeLeaseCount == 1)
        #expect(flock(lock, LOCK_EX | LOCK_NB) != 0)
        await run.cancel()
        #expect(await reader.snapshot().records.first { $0.id == b }?.activeLeaseCount == 1)
        #expect(flock(lock, LOCK_EX | LOCK_NB) != 0)
        await base.finish(.cancelled)
        #expect(await run.outcome() == .cancelled)
        let released = await reader.snapshot()
        #expect(Set(released.records.map(\.id)) == Set([a, b]))
        #expect(released.records.allSatisfy { $0.activeLeaseCount == 0 })
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        #expect(flock(lock, LOCK_UN) == 0)
        try await reader.shutdown()
    }

    @Test func r51OldPathCannotFollowReboundInstallation() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        let id = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        let lease = try await library.acquire(id)
        await library.release(lease)
        let replacement = f.root.appendingPathComponent("other-copy")
        try f.writeModel(at: replacement)
        try await library.rebind(id, to: replacement)
        let current = try await library.acquire(id)
        #expect(current.reference.directory.path == replacement.path)
        await library.release(current)
        let base = FixtureInferenceEngine()
        let engine = ModelLibraryInferenceEngine(base: base, library: library)
        try await r51ExpectRejected(lease.reference, by: engine, base: base, scenario: "old path after rebind")
        #expect(await base.submissions == 0)
        try await library.shutdown()
    }

    @Test @MainActor func preparedCopyHasIndependentIdentityAndReadinessPaths() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = ModelCatalogEntry(id: "minimax-h3-fl2va-bf16", title: "H3 fixture", repository: "fixture/model",
            revision: "42ed227ee7df40d41602854ae760620d6eb651fe", files: f.entry.files,
            workflowProfileID: "d.video.minimax-h3-fl2va-bf16-full-v1", preparation: .required).testInventory()
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        let parent = try await owner!.registerExisting(at: f.source, catalogID: raw.id)
        let output = try await owner!.prepareVideo(parent, in: f.destination)
        let inventory = await owner!.snapshot()
        let prepared = try #require(inventory.resources.first { $0.control.role == .execution })
        #expect(prepared.control.parentResourceID?.modelID == parent)
        #expect(prepared.record.registrationState == .unregistered)
        #expect(prepared.control.requiredPaths?.contains("model/weights/payload.bin") == true)
        await #expect(throws: ModelLibraryError.self) { try await owner!.registerResource(prepared.id) }
        let revision = "minimax-h3-fl2va-bf16-full-v1@" + raw.revision
        try await owner!.registerPreparedResource(prepared.id) { url in
            let directory = try ModelDirectory(url)
            #expect(try directory.read("model/config.json") == f.contents["config.json"])
            return .init(directory: url, revision: revision)
        }
        let registered = await owner!.snapshot()
        let record = try #require(registered.records.first { $0.id == prepared.record.id })
        #expect(try WorkflowModelReadiness.stamps(for: record, in: registered).count == 3)
        let lease = try await owner!.acquire(record.id)
        #expect(lease.reference.revision == revision && lease.reference.directory.path == output.path)
        await owner!.release(lease)
        let moved = output.deletingLastPathComponent().appendingPathComponent("moved-prepared")
        try FileManager.default.moveItem(at: output, to: moved)
        try await owner!.rebind(record.id, to: moved) { url in .init(directory: url, revision: revision) }
        #expect(try await owner!.resolve(record.id).directory.path == moved.path)
        #expect(try ModelDirectory(try await owner!.resolve(record.id).directory).identity.sameNode(ModelDirectory(moved).identity))
        await #expect(throws: ModelLibraryError.self) { try await owner!.acquireForBackup(record.id) }
        try await owner!.unregister(record.id)
        try await owner!.reverifyResource(prepared.id) { url in .init(directory: url, revision: revision) }
        #expect(await owner!.snapshot().records.first { $0.id == record.id }?.registrationState == .unregistered)
        try await owner!.registerPreparedResource(prepared.id) { url in .init(directory: url, revision: revision) }
        try await owner!.shutdown(); owner = nil
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        #expect(try await cold.resolve(record.id).revision == revision)
        #expect(await cold.snapshot().resources.count == 2)
        try await cold.shutdown()
    }

    @Test func completedManagedLegacyMigrationRetainsRegistrationAndExactBytes() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await self.library(f, transport: transfer)
        try await owner!.configureRoot(at: f.destination)
        _ = try await owner!.enqueueDownloads([f.entry.id], postAction: .register)
        let completed = try await wait(owner!) { $0.downloads[0].state == .completed }
        let record = completed.records[0]
        try await owner!.shutdown(); owner = nil
        let index = f.state.appendingPathComponent("index.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        object["schemaVersion"] = 1; object.removeValue(forKey: "downloads"); object.removeValue(forKey: "queueState")
        var rows = try #require(object["records"] as? [[String: Any]])
        rows[0].removeValue(forKey: "control")
        var row = try #require(rows[0]["record"] as? [String: Any]); row.removeValue(forKey: "registrationState"); rows[0]["record"] = row
        object["records"] = rows
        let original = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]); try original.write(to: index)
        let before = await transfer.requests
        let cold = try await self.library(f, transport: transfer)
        #expect(try Data(contentsOf: f.state.appendingPathComponent("index.v1.backup.json")) == original)
        let reference = try await cold.resolve(record.id)
        #expect(reference.revision == record.revision && reference.directory == record.directory)
        for (path, bytes) in f.contents { #expect(try Data(contentsOf: reference.directory.appendingPathComponent(path)) == bytes) }
        #expect(await cold.snapshot().downloads.isEmpty)
        #expect(await transfer.requests == before)
        try await cold.shutdown()
    }

    @Test(arguments: [false, true]) func retiredLocationCannotEscapeRevocationAfterRebindAndColdOpen(replaceAtSamePath: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let replacement = f.root.appendingPathComponent("other-copy")
        try f.writeModel(at: replacement)
        var owner: ModelLibrary? = try await f.library()
        let id = try await owner!.registerExisting(at: f.source, catalogID: f.entry.id)
        let old = try await owner!.resolve(id)
        try await owner!.unregister(id)
        var retired = old
        var current = replacement
        if replaceAtSamePath {
            let moved = f.root.appendingPathComponent("old-physical-copy")
            try FileManager.default.moveItem(at: f.source, to: moved)
            try FileManager.default.moveItem(at: replacement, to: f.source)
            retired = .init(directory: moved, revision: old.revision)
            current = f.source
        }
        try await owner!.rebind(id, to: current)
        await #expect(throws: ModelLibraryError.self) { try await owner!.acquireKnownResource(retired) }
        try await owner!.registerResource(.init(rawValue: id.rawValue))
        await #expect(throws: ModelLibraryError.self) { try await owner!.acquireKnownResource(retired) }
        try await owner!.shutdown(); owner = nil
        let cold = try await f.library()
        await #expect(throws: ModelLibraryError.self) { try await cold.acquireKnownResource(retired) }
        #expect(try await cold.resolve(id).directory.path == current.path)
        #expect(try Data(contentsOf: f.source.appendingPathComponent("weights/payload.bin")) == f.contents["weights/payload.bin"])
        try await cold.shutdown()
    }

    @Test func publishedResourceNeedingSupplementKeepsItsKnownLocationAfterColdOpen() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await library(f, transport: transfer)
        try await owner!.configureRoot(at: f.destination)
        _ = try await owner!.enqueueDownloads([f.entry.id])
        let complete = try await wait(owner!) { $0.downloads.first?.state == .completed }
        let location = try #require(complete.resources.first?.record.directory)
        try await owner!.shutdown(); owner = nil
        let path = f.state.appendingPathComponent("index.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var records = try #require(json["records"] as? [[String: Any]])
        var control = try #require(records[0]["control"] as? [String: Any]); control["fileState"] = "partial"
        records[0]["control"] = control; json["records"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: path)
        let cold = try await library(f, transport: transfer)
        #expect(await cold.snapshot().resources.first?.record.directory == location)
        #expect(location.path.contains("/Installations/"))
        try await cold.shutdown()
    }

    @Test func aceInstalledTreeKeepsOriginalAndManagedFilesAcrossColdOpens() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == LegacyDecoderInventory.catalogID })
        let old = LegacyDecoderInventory.legacyInstallation(current)
        // Use real filesystem identities for all 22 paths, with tiny stand-ins.
        // Only the recorded recipe seal is substituted to simulate the old index.
        let files = try old.files.map { file in
            let url = f.source.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data(file.path.utf8)
            try data.write(to: url)
            return ModelFile(path: file.path, size: UInt64(data.count),
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        let tiny = ModelCatalogEntry(id: old.id, title: old.title, repository: old.repository,
            revision: old.revision, files: files, workflowProfileID: old.workflowProfileID, workflowIdentity: old.workflowIdentity)
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [tiny])
        try await owner!.configureRoot(at: f.destination)
        let original = try await owner!.registerExisting(at: f.source, catalogID: tiny.id)
        let copy = try await owner!.copyExistingToLibrary(original)
        let managed = try #require(await owner!.snapshot().records.first { $0.id == copy }?.directory)
        try await owner!.shutdown(); owner = nil
        let paths = Set(files.map(\.path))
        let before = try [f.source, managed].map { try ModelDirectory($0).requiredTree(paths: paths) }
        let url = f.state.appendingPathComponent("index.json")
        let index = try String(contentsOf: url, encoding: .utf8)
        let saved = try index.replacingOccurrences(of: ModelLibrary.recipeIdentity(tiny), with: ModelLibrary.recipeIdentity(old))
        #expect(saved != index)
        try Data(saved.utf8).write(to: url)
        for _ in 0..<2 {
            let library = try await ModelLibrary(stateDirectory: f.state, catalog: [current])
            for id in [original, copy] {
                let lease = try await library.acquire(id)
                let installed = try await library.catalogEntry(for: id)
                #expect(installed.files == old.files)
                #expect(try await library.conversionSource(for: id) == current)
                await library.release(lease)
            }
            let snapshot = await library.snapshot()
            #expect(snapshot.catalog == [current] && snapshot.downloads.isEmpty)
            try await library.shutdown()
        }
        let after = try [f.source, managed].map { try ModelDirectory($0).requiredTree(paths: paths) }
        #expect(before == after)
    }
}
