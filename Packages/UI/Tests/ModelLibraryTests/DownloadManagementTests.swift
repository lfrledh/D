import CryptoKit
import Darwin
import DInference
import Foundation
import Synchronization
import Testing
@testable import DWorkbench

@Suite(.serialized)
struct DownloadManagementTests {
    private func wait(_ library: ModelLibrary, _ condition: (ModelLibrarySnapshot) -> Bool) async throws -> ModelLibrarySnapshot {
        for _ in 0..<500 {
            let value = await library.snapshot()
            if condition(value) { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ModelLibraryError.storage("Fixture condition timed out")
    }
    private func entry(_ f: LibraryFixture, id: String, preparation: ModelPreparation = .none, single: Bool = false) -> ModelCatalogEntry {
        .init(id: id, title: id, repository: "fixture/" + id, revision: f.entry.revision,
              files: single ? [f.entry.files[0]] : f.entry.files, imageProfile: .flux2Klein, preparation: preparation)
    }
    private func library(_ f: LibraryFixture, transport: FixtureTransfer, catalog: [ModelCatalogEntry]? = nil,
                         fault: FixtureFault = FixtureFault(), clock: FixtureClock? = nil) async throws -> ModelLibrary {
        try await ModelLibrary(stateDirectory: f.state, catalog: catalog ?? [f.entry], transport: transport,
            now: { clock?.now ?? Date() }, sleepUntil: { deadline in
                if let clock { try await clock.sleep(until: deadline) }
                else { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            }, checkpoint: { try fault.check($0) })
    }

    @Test func r52StorageProjectionSeparatesReferencesAndConnection() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transport)
        let proposed = f.root.appendingPathComponent("Support/Models", isDirectory: true)
        let empty = await library.storageStatus(defaultRoot: proposed)
        #expect(empty.state == .unconfigured && empty.external.isEmpty && empty.foreign.isEmpty)
        #expect(empty.downloadURL == proposed && empty.capacitySource?.path == f.root.path)
        #expect(empty.availableBytes != nil && empty.volumeUUID != nil)
        #expect(!FileManager.default.fileExists(atPath: proposed.path))
        do {
            _ = try await library.enqueueDownloads([f.entry.id])
            Issue.record("Unconfigured location accepted")
        } catch ModelLibraryError.unavailable(_, let key, _) {
            #expect(key == "model.failure.librarySelectionRequired")
        }
        let external = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        let withExternal = await library.storageStatus(defaultRoot: proposed)
        #expect(withExternal.state == .unconfigured && withExternal.external.first?.id == external)
        #expect(!FileManager.default.fileExists(atPath: proposed.path))
        try await library.configureDefaultDownloadRoot(matching: withExternal, defaultRoot: proposed)
        let connected = await library.storageStatus(defaultRoot: proposed)
        let original = try #require(connected.connectedRootID)
        #expect(connected.state == .connected && connected.rootURL?.path == proposed.path)
        #expect(connected.capacitySource?.lastPathComponent == ".d-model-library")
        #expect(connected.external.count == 1)
        let moved = f.root.appendingPathComponent("disconnected")
        try FileManager.default.moveItem(at: proposed, to: moved)
        let offline = await library.storageStatus(defaultRoot: proposed)
        #expect(offline.state == .disconnected && offline.needsReselection)
        #expect(offline.downloadURL == nil && offline.availableBytes == nil && offline.connectedRootID == nil)
        do {
            try await library.configureDefaultDownloadRoot(matching: withExternal, defaultRoot: proposed)
            Issue.record("Unconfigured or stale location accepted")
        } catch ModelLibraryError.libraryLocationRequired {}
        #expect(!FileManager.default.fileExists(atPath: proposed.path))
        try FileManager.default.moveItem(at: moved, to: proposed)
        try await library.configureRoot(at: proposed)
        let reconnected = await library.storageStatus()
        #expect(reconnected.state == .connected && reconnected.connectedRootID != original)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.enqueueDownloads([f.entry.id], expectedRoot: original)
        }
        #expect(await transport.requests == 0)
        try await library.shutdown()
    }

    @Test(arguments: [false, true]) func r52DefaultDownloadUsesConfirmedVolume(scarce: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry],
                                              transport: transfer, availableBytesOverride: scarce ? 1 : nil)
        let root = f.root.appendingPathComponent("Support/Models", isDirectory: true)
        let initial = await library.storageStatus(defaultRoot: root)
        try await library.configureDefaultDownloadRoot(matching: initial, defaultRoot: root)
        let connected = await library.storageStatus()
        if scarce {
            #expect(connected.availableBytes == 1)
            do {
                _ = try await library.enqueueDownloads([f.entry.id], expectedRoot: connected.connectedRootID)
                Issue.record("Unexpected admission")
            } catch ModelLibraryError.insufficientSpace(_, let free) { #expect(free == 1) }
            #expect(await transfer.requests == 0)
        } else {
            _ = try await library.enqueueDownloads([f.entry.id], expectedRoot: connected.connectedRootID)
            let done = try await wait(library) { $0.downloads.first?.state == .completed }
            let result = try #require(done.records.first?.directory)
            #expect(result.path.hasPrefix(root.path + "/.d-model-library/Installations/"))
            for (file, expected) in f.contents {
                #expect(try Data(contentsOf: result.appendingPathComponent(file)) == expected)
            }
        }
        try await library.shutdown()
    }

    @Test func retiredAudioCannotCreateANewDownloadOrLocalBinding() async throws {
        let f = try LibraryFixture()
        defer { f.clean() }
        let retired = ModelCatalogEntry(id: "stable-audio-small-music", title: "Retired fixture",
            repository: f.entry.repository, revision: f.entry.revision, files: f.entry.files)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [retired, f.entry])
        try await library.configureRoot(at: f.destination)
        let snapshot = await library.snapshot()
        #expect(snapshot.catalog.contains(retired))
        do {
            _ = try await library.enqueueDownloads([f.entry.id, retired.id], startIfIdle: false)
            Issue.record("Mixed batch unexpectedly created a retired-model download.")
        } catch {
            #expect(DIssue.presentation(for: error)?.code == "model.availability.notInThisVersion")
        }
        do {
            _ = try await library.registerExisting(at: f.source, catalogID: retired.id)
            Issue.record("Unexpected retired-model binding.")
        } catch {
            #expect(DIssue.presentation(for: error)?.code == "model.availability.notInThisVersion")
        }
        let matches = try await library.inspectLocalCandidates(at: f.source, validatePrepared: nil)
        #expect(matches.map(\.catalogID) == [f.entry.id])
        let after = await library.snapshot()
        #expect(after.resources.isEmpty && after.downloads.isEmpty)
    }

    @Test(arguments: [ModelDownloadPostAction.filesOnly, .register])
    func downloadIntentAndHistoryAreIndependent(intent: ModelDownloadPostAction) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents), library = try await self.library(f, transport: transport)
        try await library.configureRoot(at: f.destination)
        let task = try await library.enqueueDownloads([f.entry.id], postAction: intent)[0]
        let done = try await wait(library) { $0.downloads.first?.state == .completed }
        let resource = try #require(done.resources.first)
        #expect(resource.control.fileState == .verified)
        #expect(resource.record.registrationState == (intent == .register ? .registered : .unregistered))
        if intent == .filesOnly { await #expect(throws: ModelLibraryError.self) { try await library.acquire(resource.record.id) } }
        let count = await transport.requests
        try await library.reverifyResource(resource.id)
        #expect(await library.snapshot().records[0].registrationState == resource.record.registrationState)
        try await library.registerResource(resource.id)
        let lease = try await library.acquire(resource.record.id)
        await #expect(throws: ModelLibraryError.self) { try await library.deleteOwnedCopy(resource.id) }
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(resource.record.id) }
        await library.release(lease)
        try await library.clearDownloadHistory([task.id])
        #expect(await library.snapshot().downloads.isEmpty)
        #expect(await library.snapshot().resources[0].control.origin == .download)
        try await library.unregister(resource.record.id)
        await #expect(throws: ModelLibraryError.self) { try await library.acquireKnownResource(lease.reference) }
        await #expect(throws: ModelLibraryError.self) { try await library.acquireKnownResource(.init(directory: lease.reference.directory)) }
        await #expect(throws: ModelLibraryError.self) { try await library.acquireKnownResource(.init(directory: lease.reference.directory, revision: "wrong")) }
        try await library.registerResource(resource.id)
        _ = try await library.enqueueDownloads([f.entry.id])
        #expect(await transport.requests == count)
        #expect(try ModelDirectory(lease.reference.directory).verify(f.entry.files).count == 2)
        try await library.shutdown()
    }
    // A remount changes st_dev without changing the original volume or inode.
    // Alter only persisted fixture metadata; no system mount/permission changes.
    private func simulateRemountedIndex(_ f: LibraryFixture, volume: String? = nil) throws {
        let url = f.state.appendingPathComponent("index.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func remap(_ value: Any) -> Any {
            if let d = value as? [String: Any] {
                var next = d.mapValues(remap)
                if d["inode"] != nil, let device = d["device"] as? NSNumber { next["device"] = device.int64Value + 1000 }
                return next
            }
            if let a = value as? [Any] { return a.map(remap) }
            return value
        }
        json = remap(json) as! [String: Any]
        // Exercise the legacy public bookmark resource value, not just new fields.
        json.removeValue(forKey: "rootVolumeUUID")
        let legacyBookmark = try f.destination.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        #expect(NSURL.resourceValues(forKeys: [.volumeUUIDStringKey], fromBookmarkData: legacyBookmark)?[.volumeUUIDStringKey] as? String != nil)
        json["rootBookmark"] = legacyBookmark.base64EncodedString()
        if let volume { json["rootVolumeUUID"] = volume }
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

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

    @Test(arguments: ["state.beforeWrite", "state.afterRename"])
    func explicitReverificationSaveFailureHasNoPhantomWorker(point: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents), fault = FixtureFault()
        let owner = try await library(f, transport: transfer, fault: fault)
        try await owner.configureRoot(at: f.destination)
        let task = try await owner.enqueueDownloads([f.entry.id], postAction: .register)[0]
        let done = try await wait(owner) { $0.downloads.first?.state == .completed }
        fault.arm(point)
        await #expect(throws: (any Error).self) { try await owner.reverifyResource(task.resourceID) }
        #expect(await owner.snapshot().records.first?.state != .verifying)
        #expect(await owner.snapshot().downloads == done.downloads)
        fault.clear()
        try await owner.reverifyResource(task.resourceID)
        _ = try await owner.resolve(task.resourceID.modelID)
        try await owner.shutdown()
    }

    @Test func preparedPostActionDoesNotBlockNextDownload() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transport, catalog: [entry(f, id: "raw", preparation: .required), entry(f, id: "ready")])
        try await library.configureRoot(at: f.destination)
        _ = try await library.enqueueDownloads(["raw", "ready"], postAction: .register)
        let done = try await wait(library) { $0.downloads.count == 2 && $0.downloads.allSatisfy { $0.state == .completed } }
        #expect(done.downloads[0].postActionError == nil)
        #expect(done.resources[0].record.state == .preparationRequired)
        #expect(done.resources[0].record.registrationState == .pending)
        #expect(done.resources[1].record.registrationState == .registered)
        #expect(await transport.maximumActive <= 2)
        try await library.shutdown()
    }
    @Test(arguments: [true, false])
    func retiredDownloadOnUpgradeDoesNotBlockActiveQueue(paused: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents)
        let legacy = entry(f, id: "previously-offered")
        let retired = entry(f, id: "stable-audio-small-music")
        let live = entry(f, id: "available")
        do {
            let source = try await library(f, transport: transport, catalog: [legacy, live])
            try await source.configureRoot(at: f.destination)
            let tasks = try await source.enqueueDownloads([legacy.id, live.id], startIfIdle: false)
            if paused { try await source.pauseDownload(tasks[0].id) }
            try await source.shutdown()
        }
        // Emit a genuine old task for a now-withdrawn catalog ID without
        // enabling its installation in the current build.
        let index = f.state.appendingPathComponent("index.json")
        let prior = try String(contentsOf: index, encoding: .utf8)
        let fixture = try prior.replacingOccurrences(of: ModelLibrary.recipeIdentity(legacy),
                                                     with: ModelLibrary.recipeIdentity(retired))
                               .replacingOccurrences(of: legacy.id, with: retired.id)
        try Data(fixture.utf8).write(to: index, options: .atomic)
        let upgraded = try await library(f, transport: transport, catalog: [retired, live])
        let frozen = try #require(await upgraded.snapshot().downloads.first)
        #expect(frozen.catalogID == retired.id && frozen.attempts == 0)
        try await upgraded.resumeQueue(includePaused: true)
        let after = try await wait(upgraded) { $0.queueError != nil || $0.downloads[1].state == .completed }
        #expect(after.downloads[0] == frozen)
        #expect(after.queueError == nil && after.downloads[1].state == .completed)
        #expect(Set(await transport.requestedRepositories) == ["/fixture/available"])
        try await upgraded.shutdown()
    }

    @Test func deletedPausedOwnerDoesNotBlockNextDownloadOnReopen() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents)
        let catalog = [entry(f, id: "a"), entry(f, id: "b")]
        do {
            let library = try await self.library(f, transport: transport, catalog: catalog)
            try await library.configureRoot(at: f.destination)
            let tasks = try await library.enqueueDownloads(["a", "b"], startIfIdle: false)
            try await library.pauseDownload(tasks[0].id)
            try await library.deleteOwnedCopy(tasks[0].resourceID)
            try await library.shutdown()
        }
        let reopened = try await self.library(f, transport: transport, catalog: catalog)
        #expect(await transport.requests == 0)
        try await reopened.resumeQueue(includePaused: true)
        let done = try await wait(reopened) { $0.queueError != nil || $0.downloads[1].state == .completed }
        #expect(done.queueError == nil)
        #expect(done.downloads[0].state == .paused && done.resources[0].control.fileState == .deleted)
        #expect(done.downloads[1].state == .completed)
        #expect(Set(await transport.requestedRepositories) == ["/fixture/b"])
        try await reopened.shutdown()
    }

    @Test func busyQueuePersistsDeduplicatesAndReordersWithoutPreemption() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents, gated: true)
        let catalog = [entry(f, id: "a"), entry(f, id: "b"), entry(f, id: "c")]
        let library = try await self.library(f, transport: transport, catalog: catalog)
        try await library.configureRoot(at: f.destination)
        let a = try await library.enqueueDownloads(["a"])[0]
        _ = try await wait(library) { $0.downloads.first?.attempts == 1 }
        let rest = try await library.enqueueDownloads(["b", "c"])
        let duplicate = try await library.enqueueDownloads(["a", "b"])
        #expect(duplicate.map(\.id) == [a.id, rest[0].id])
        try await library.moveWaitingDownload(rest[1].id, before: rest[0].id)
        let bytes = try Data(contentsOf: f.state.appendingPathComponent("index.json"))
        let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect((object["downloads"] as? [[String: Any]])?.count == 3)
        await #expect(throws: ModelLibraryError.self) { try await library.moveWaitingDownload(a.id, before: rest[0].id) }
        await #expect(throws: ModelLibraryError.self) { try await library.clearDownloadHistory([a.id]) }
        #expect(await library.snapshot().downloads.filter { $0.id != a.id }.allSatisfy { $0.attempts == 0 })
        #expect(await transport.requestedRepositories.allSatisfy { $0 == "/fixture/a" })
        await transport.openGate()
        let done = try await wait(library) { $0.downloads.allSatisfy { $0.state == .completed } }
        var order: [String] = []
        for value in await transport.requestedRepositories where order.last != value { order.append(value) }
        #expect(order == ["/fixture/a", "/fixture/c", "/fixture/b"])
        #expect(done.downloads.map(\.catalogID) == ["a", "c", "b"])
        #expect(await transport.maximumActive <= 2)
        try await library.shutdown()
    }
    @Test(arguments: [false, true], [false, true])
    func cancelDrainClearAndContinueKeepControl(discard: Bool, lateFailure: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents, gated: true, transient: lateFailure)
        var owner: ModelLibrary? = try await self.library(f, transport: transport)
        let id: ModelResourceID
        do {
            let library = try #require(owner)
            try await library.configureRoot(at: f.destination)
            let task = try await library.enqueueDownloads([f.entry.id])[0]; id = task.resourceID
            while await transport.requests == 0 { await Task.yield() }
            let cancelling = Task { try await library.cancelDownload(task.id, keepPartial: !discard) }
            _ = try await wait(library) { $0.downloads[0].state == .cancelled }
            await #expect(throws: ModelLibraryError.self) { try await library.clearDownloadHistory([task.id]) }
            let pausing = Task { try await library.pauseQueue() } // newer decision must win
            await Task.yield()
            await transport.openGate(); try await cancelling.value; try await pausing.value
            #expect(await library.snapshot().queueState == .paused)
            #expect(await library.snapshot().downloads[0].state == .cancelled)
            #expect(await library.snapshot().resources[0].record.registrationState == .unregistered)
            #expect(await library.snapshot().downloads[0].automaticRetries == 0)
            #expect(await library.snapshot().downloads[0].error == nil)
            try await library.clearDownloadHistory([task.id])
            #expect(await library.snapshot().downloads.isEmpty)
            try await library.shutdown()
        }
        owner = nil
        await transport.clearFailure()
        let reopened = try await self.library(f, transport: transport)
        let before = await transport.requests
        try await Task.sleep(for: .milliseconds(40)); #expect(await transport.requests == before)
        #expect(await reopened.snapshot().queueState == .waitingForResume)
        if discard { #expect(await reopened.snapshot().resources[0].control.fileState == .deleted) }
        else {
            let next = try await reopened.continuePartial(id)
            #expect(next.resourceID == id)
            _ = try await wait(reopened) { $0.downloads.first?.state == .completed }
        }
        try await reopened.shutdown()
    }
    @Test func individualPauseDoesNotResumeWithQueue() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents, gated: true)
        let library = try await self.library(f, transport: transport, catalog: [entry(f, id: "a"), entry(f, id: "b")])
        try await library.configureRoot(at: f.destination)
        let tasks = try await library.enqueueDownloads(["a", "b"])
        while await transport.requests == 0 { await Task.yield() }
        let pause = Task { try await library.pauseDownload(tasks[0].id) }
        _ = try await wait(library) { $0.downloads[0].state == .paused }
        await transport.openGate(); try await pause.value
        _ = try await wait(library) { $0.downloads[1].state == .completed }
        try await library.resumeQueue()
        #expect(await library.snapshot().downloads[0].state == .paused)
        try await library.shutdown()
    }
    @Test func r5OversizePartialCannotBeClaimedByDelete() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transport = FixtureTransfer(f.contents, transient: true)
        let library = try await self.library(f, transport: transport, clock: FixtureClock())
        try await library.configureRoot(at: f.destination)
        let task = try await library.enqueueDownloads([f.entry.id], postAction: .register)[0]
        _ = try await wait(library) { $0.downloads[0].state == .waitingRetry }
        try await library.pauseDownload(task.id)
        let file = f.entry.files[0]
        let url = f.destination.appendingPathComponent(".d-model-library/Staging/" + task.resourceID.modelID.description + "/Content/" + file.path)
        let handle = try FileHandle(forWritingTo: url)
        let extra = Data(repeating: 0x36, count: Int(file.size + 1))
        try handle.write(contentsOf: extra)
        try handle.close()
        await #expect(throws: ModelLibraryError.self) { try await library.deleteOwnedCopy(task.resourceID) }
        #expect(try Data(contentsOf: url) == extra)
        try await library.shutdown()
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

    @Test func r5ReviewedPartialCannotDeleteCompletedRetry() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let clock = FixtureClock(), transport = FixtureTransfer(f.contents, transient: true)
        let library = try await self.library(f, transport: transport, catalog: [entry(f, id: "retry", single: true)], clock: clock)
        try await library.configureRoot(at: f.destination)
        _ = try await library.enqueueDownloads(["retry"], postAction: .register)
        let waiting = try await wait(library) { $0.downloads[0].state == .waitingRetry }
        let stale = try #require(waiting.resources.first)
        await transport.clearFailure()
        clock.advance(to: try #require(waiting.downloads[0].earliestRetry))
        let done = try await wait(library) { $0.downloads[0].state == .completed }
        let fresh = try #require(done.resources.first)
        try #require(stale.id == fresh.id && fresh.control.fileState == .verified)
        try #require(stale.control.downloadOwner != fresh.control.downloadOwner)
        await #expect(throws: ModelLibraryError.self) { try await library.deleteOwnedCopy(stale.id, expected: stale) }
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(stale.record.id, expected: stale) }
        #expect(await library.snapshot() == done)
        let lease = try await library.acquire(fresh.record.id)
        await library.release(lease)
        try await library.shutdown()
    }

    @Test func retryDeadlinesAreBoundedAndSurviveHistoryRemoval() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let clock = FixtureClock(), transport = FixtureTransfer(f.contents, transient: true)
        let library = try await self.library(f, transport: transport, catalog: [entry(f, id: "retry", single: true)], clock: clock)
        try await library.configureRoot(at: f.destination)
        _ = try await library.enqueueDownloads(["retry"])
        for retry in 1...3 {
            let waiting = try await wait(library) { $0.downloads[0].state == .waitingRetry && $0.downloads[0].automaticRetries == retry }
            let deadline = try #require(waiting.downloads[0].earliestRetry)
            #expect(deadline.timeIntervalSince(clock.now) == [2.0, 5.0, 15.0][retry - 1])
            clock.advance(to: deadline)
        }
        let failed = try await wait(library) { $0.downloads[0].state == .failed }
        #expect(failed.downloads[0].attempts == 4)
        #expect(await transport.requests == 4)
        try await library.shutdown()
    }
    @Test func restartDuringThrottlePreservesDownloadedFileAndIntent() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let clock = FixtureClock(), deadline = clock.now.addingTimeInterval(7200)
        let transport = FixtureTransfer(f.contents, transient: true, retryAfter: deadline)
        await transport.allowFirstFile()
        let library = try await self.library(f, transport: transport, catalog: [entry(f, id: "retry")], clock: clock)
        try await library.configureRoot(at: f.destination)
        let task = try await library.enqueueDownloads(["retry"])[0]
        let failed = try await wait(library) { $0.downloads.first?.state == .failed }
        let partial = try #require(failed.records.first?.downloadedBytes)
        #expect(partial > 0)
        await #expect(throws: ModelLibraryError.self) { try await library.restart(task.resourceID.modelID) }
        let after = await library.snapshot()
        #expect(after.records.first?.downloadedBytes == partial)
        #expect(after.downloads.first == failed.downloads.first)
        #expect(await transport.requests == 2)
        try await library.shutdown()
    }
    @Test func retryAfterRemainsInResourceAfterCancelAndClear() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let clock = FixtureClock(), deadline = clock.now.addingTimeInterval(7200)
        let transport = FixtureTransfer(f.contents, transient: true, retryAfter: deadline)
        let library = try await self.library(f, transport: transport, catalog: [entry(f, id: "retry", single: true)], clock: clock)
        try await library.configureRoot(at: f.destination)
        let task = try await library.enqueueDownloads(["retry"])[0]
        _ = try await wait(library) { $0.downloads[0].state == .failed }
        try await library.clearDownloadHistory([task.id])
        await #expect(throws: ModelLibraryError.self) { try await library.continuePartial(task.resourceID) }
        #expect(await transport.requests == 1)
        try await library.shutdown()
    }
    @Test func receiptOnlyRetryLeavesPausedSiblingAlone() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transport = FixtureTransfer(f.contents, gated: true)
        let catalog = [entry(f, id: "published"), entry(f, id: "next")]
        do {
            let library = try await self.library(f, transport: transport, catalog: catalog, fault: fault)
            try await library.configureRoot(at: f.destination)
            let submitted = try await library.enqueueDownloads(["published", "next"], postAction: .register)
            try await library.pauseDownload(submitted[1].id)
            fault.arm("completion.beforeWrite"); await transport.openGate()
            let stopped = try await wait(library) { $0.queueError != nil && $0.downloads[0].state != .downloading }
            #expect(stopped.resources[0].control.fileState == .verified)
            #expect(stopped.downloads[1].state == .paused)
            fault.clear(); try await library.shutdown()
        }
        let count = await transport.requests
        let reopened = try await ModelLibrary(stateDirectory: f.state, catalog: catalog, transport: transport,
                                              availableBytesOverride: 1)
        let prior = await reopened.snapshot()
        let first = prior.downloads[0]
        try #require(prior.resources[0].needsCompletionReceipt(first))
        await #expect(throws: ModelLibraryError.self) {
            try await reopened.cancelDownload(first.id, keepPartial: false, expected: .init(first))
        }
        #expect(await reopened.snapshot() == prior)
        _ = try await reopened.continueDownload(first.id, expectedGeneration: first.generation)
        let after = await reopened.snapshot()
        #expect(after.downloads[1] == prior.downloads[1])
        #expect(after.queueState == prior.queueState)
        #expect(after.downloads[0].state == .completed)
        #expect(after.records[0].registrationState == .registered)
        #expect(await transport.requests == count)
        try await reopened.shutdown()
    }

    @Test func publishedReceiptRecoveryDoesNotNeedSpaceForTheNextQueuedDownload() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transport = FixtureTransfer(f.contents, gated: true)
        let catalog = [entry(f, id: "published"), entry(f, id: "next")]
        do {
            let library = try await self.library(f, transport: transport, catalog: catalog, fault: fault)
            try await library.configureRoot(at: f.destination)
            _ = try await library.enqueueDownloads(["published", "next"], postAction: .register)
            fault.arm("completion.beforeWrite"); await transport.openGate()
            let stopped = try await wait(library) { $0.queueError != nil && $0.downloads[0].state != .downloading }
            #expect(stopped.resources[0].control.fileState == .verified)
            #expect(stopped.downloads[1].state == .queued)
            fault.clear(); try await library.shutdown()
        }
        let count = await transport.requests
        let reopened = try await ModelLibrary(stateDirectory: f.state, catalog: catalog, transport: transport,
                                              availableBytesOverride: 1)
        try await reopened.resumeQueue(includePaused: true)
        let after = try await wait(reopened) { $0.downloads[1].state == .failed }
        #expect(after.downloads[0].state == .completed)
        #expect(after.records[0].registrationState == .registered)
        #expect(await transport.requests == count)
        try await reopened.shutdown()
    }

    @Test(arguments: ["completion.beforeWrite", "registration.beforeWrite"])
    func completionAndRegistrationSaveFailuresStayDistinct(point: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transport = FixtureTransfer(f.contents, gated: true)
        do {
            let library = try await self.library(f, transport: transport, fault: fault)
            try await library.configureRoot(at: f.destination)
            _ = try await library.enqueueDownloads([f.entry.id], postAction: .register)
            fault.arm(point); await transport.openGate()
            let stopped = try await wait(library) { $0.queueError != nil && $0.downloads[0].state != .downloading }
            #expect(stopped.resources[0].control.fileState == .verified)
            if point.hasPrefix("completion") { #expect(stopped.downloads[0].state != .completed) }
            else { #expect(stopped.downloads[0].state == .completed); #expect(stopped.downloads[0].postActionError != nil) }
            await #expect(throws: ModelLibraryError.self) { try await library.acquire(stopped.records[0].id) }
            fault.clear(); try await library.shutdown()
        }
        if point.hasPrefix("completion") {
            let count = await transport.requests
            let reopened = try await self.library(f, transport: transport)
            try await reopened.resumeQueue(includePaused: true)
            let recovered = try await wait(reopened) { $0.downloads[0].state == .completed }
            #expect(recovered.records[0].registrationState == .registered)
            #expect(await transport.requests == count)
            try await reopened.shutdown()
        }
    }
    @Test(arguments: ["deleteIntent.beforeWrite", "deleteIntent.afterRename", "delete.unlink.weights/payload.bin", "deleteResult.beforeWrite"])
    func deletionIntentAndTombstoneSurviveFailures(point: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transport = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await self.library(f, transport: transport, fault: fault)
        var resource: ModelResource!
        do {
            let library = try #require(owner)
            try await library.configureRoot(at: f.destination)
            _ = try await library.enqueueDownloads([f.entry.id], postAction: .register)
            resource = try await wait(library) { $0.downloads[0].state == .completed }.resources[0]
            fault.arm(point)
            await #expect(throws: (any Error).self) { try await library.deleteOwnedCopy(resource.id) }
            if point.hasPrefix("deleteIntent") {
                #expect(try ModelDirectory(resource.record.directory!).verify(f.entry.files).count == 2)
                // The same still-failing intent must also block a second destructive call.
                await #expect(throws: (any Error).self) { try await library.deleteOwnedCopy(resource.id) }
                #expect(try ModelDirectory(resource.record.directory!).verify(f.entry.files).count == 2)
            }
            fault.clear()
        }
        // No shutdown: cold-read exactly the failed operation's persisted state.
        owner = nil
        let reopened = try await self.library(f, transport: transport, fault: fault)
        try await reopened.deleteOwnedCopy(resource.id)
        let done = await reopened.snapshot()
        #expect(done.resources[0].record.registrationState == .registered)
        #expect(done.resources[0].control.fileState == .deleted)
        #expect(done.downloads[0].state == .completed)
        await #expect(throws: ModelLibraryError.self) { try await reopened.acquire(resource.record.id) }
        #expect(!FileManager.default.fileExists(atPath: resource.record.directory!.path))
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
    @Test(arguments: ["installed", "preparationRequired", "registered", "queued", "downloading", "pausing", "verifying", "publishing", "paused", "failed"])
    func legacyMigrationPreservesExactBytesAndDoesNotDownload(state: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        var owner: ModelLibrary? = try await f.library()
        let id = try await owner!.registerExisting(at: f.source, catalogID: f.entry.id)
        try await owner!.shutdown(); owner = nil
        let index = f.state.appendingPathComponent("index.json")
        let current = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var oldRecord = try #require((current["records"] as? [[String: Any]])?.first)
        oldRecord.removeValue(forKey: "control"); oldRecord.removeValue(forKey: "deletion")
        var record = try #require(oldRecord["record"] as? [String: Any]); record["state"] = state; record.removeValue(forKey: "registrationState")
        oldRecord["record"] = record
        var legacy: [String: Any] = ["schemaVersion": 1, "libraryID": current["libraryID"]!, "revision": current["revision"]!, "records": [oldRecord]]
        for key in ["rootBookmark", "rootURL", "rootIdentity", "downloadCredentialBookmark"] { legacy[key] = current[key] }
        let original = try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys]); try original.write(to: index)
        let transport = FixtureTransfer(f.contents), migrated = try await self.library(f, transport: transport)
        let result = await migrated.snapshot()
        #expect(result.records[0].id == id)
        #expect(result.records[0].registrationState == (state == "installed" ? .registered : .unregistered))
        #expect(result.resources[0].control.lastVerified == nil)
        #expect(try Data(contentsOf: f.state.appendingPathComponent("index.v1.backup.json")) == original)
        #expect(await transport.requests == 0)
        let before = try Data(contentsOf: index)
        for _ in 0..<100 { _ = await migrated.snapshot() }
        #expect(try Data(contentsOf: index) == before)
        try await migrated.shutdown()
    }
    @Test func batchChargesTwoRealTargetsOnceEachBeforeAnyTransfer() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let catalog = try ModelCatalog.entries().filter { ["qwen25-7b-q4", "qwen35-9b-q4"].contains($0.id) }
        try #require(catalog.count == 2)
        let available: UInt64 = 7 * 1024 * 1024 * 1024
        let reserve: UInt64 = 64 * 1024 * 1024
        let required = catalog.reduce(reserve) { $0 + $1.totalBytes }
        #expect(catalog.allSatisfy { $0.totalBytes + reserve < available } && required > available)
        let transfer = FixtureTransfer(f.contents)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: catalog,
                                             transport: transfer, availableBytesOverride: available)
        try await library.configureRoot(at: f.destination)
        do {
            _ = try await library.enqueueDownloads([catalog[0].id, catalog[0].id, catalog[1].id])
            Issue.record("Individually admissible downloads overcommitted the volume")
        } catch ModelLibraryError.insufficientSpace(let needs, let free) {
            #expect(needs == required && free == available)
        }
        #expect(await library.snapshot().resources.isEmpty)
        #expect(await library.snapshot().downloads.isEmpty)
        #expect(await transfer.requests == 0)
        try await library.shutdown()
    }

    @Test func queueReservationFollowsTargetThroughReopenPauseCancelAndRetry() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        // Equal hashes, distinct destination files. No shared on-disk object.
        let a = entry(f, id: "fixture-a"), b = entry(f, id: "fixture-b")
        let transfer = FixtureTransfer(f.contents)
        func open() async throws -> ModelLibrary {
            try await ModelLibrary(stateDirectory: f.state, catalog: [a,b], transport: transfer,
                                   availableBytesOverride: a.totalBytes + 64 * 1024 * 1024)
        }
        let first: ModelDownloadTask
        do {
            let source = try await open()
            try await source.configureRoot(at: f.destination)
            let tasks = try await source.enqueueDownloads([a.id,a.id], startIfIdle: false)
            first = try #require(tasks.first)
            #expect(await source.snapshot().downloads.count == 1)
            try await source.shutdown()
        }
        let reopened = try await open()
        await #expect(throws: ModelLibraryError.self) { try await reopened.enqueueDownloads([b.id], startIfIdle: false) }
        #expect(await reopened.snapshot().downloads.count == 1)
        try await reopened.pauseDownload(first.id)
        let second = try await reopened.enqueueDownloads([b.id], startIfIdle: false)[0]
        await #expect(throws: ModelLibraryError.self) { try await reopened.resumeQueue(includePaused: true) }
        #expect(await reopened.snapshot().downloads.first(where: { $0.id == second.id })?.state == .queued)
        await #expect(throws: ModelLibraryError.self) {
            try await reopened.continuePartial(first.resourceID, resumeQueue: false)
        }
        #expect(await reopened.snapshot().downloads.first(where: { $0.id == first.id })?.state == .paused)
        try await reopened.cancelDownload(second.id)
        _ = try await reopened.continuePartial(first.resourceID, resumeQueue: false)
        #expect(await transfer.requests == 0)
        try await reopened.resumeQueue()
        _ = try await wait(reopened) { $0.downloads.first(where: { $0.id == first.id })?.state == .completed }
        try await reopened.pauseQueue()
        let requests = await transfer.requests
        let next = try await reopened.enqueueDownloads([a.id,b.id], startIfIdle: false)
        #expect(next.last?.state == .queued && next.last?.attempts == 0)
        #expect(await reopened.snapshot().downloads.filter { $0.catalogID == a.id }.count == 1)
        #expect(await transfer.requests == requests)
        try await reopened.shutdown()
    }

    @Test func enqueueBatchFailureLeavesNoUncommittedResource() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents), library = try await self.library(f, transport: transfer)
        try await library.configureRoot(at: f.destination)
        await #expect(throws: ModelLibraryError.self) { try await library.enqueueDownloads([f.entry.id, "not-catalog"]) }
        #expect(await library.snapshot().resources.isEmpty)
        #expect(await library.snapshot().downloads.isEmpty)
        #expect(await transfer.requests == 0)
        try await library.shutdown()
    }
}

private final class FixtureFault: Sendable {
    private let point = Mutex<String?>(nil)
    func arm(_ value: String) { point.withLock { $0 = value } }
    func clear() { point.withLock { $0 = nil } }
    func check(_ value: String) throws {
        if point.withLock({ $0 == value }) { throw ModelLibraryError.storage("Injected " + value) }
    }
}
private actor FixtureTransfer: ModelRangeTransport {
    let contents: [String: Data]
    var gated: Bool
    var transient: Bool
    var successfulBeforeFailure = 0
    func allowFirstFile() { successfulBeforeFailure = 1 }
    let retryAfter: Date?
    var requests = 0
    var requestedRepositories: [String] = []
    var active = 0
    var maximumActive = 0
    var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ contents: [String: Data], gated: Bool = false, transient: Bool = false, retryAfter: Date? = nil) {
        self.contents = contents; self.gated = gated; self.transient = transient; self.retryAfter = retryAfter
    }
    func download(_ range: ModelByteRange, to descriptor: Int32) async throws {
        requestedRepositories.append(range.url.path.components(separatedBy: "/resolve/")[0])
        requests += 1; active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        if gated { await withCheckedContinuation { waiters.append($0) } } // deliberately returns late after cancellation
        if transient && requests > successfulBeforeFailure { throw ModelTransientDownloadError(status: 503, retryAfter: retryAfter) }
        guard let value = contents.first(where: { range.url.path.hasSuffix($0.key) })?.value else { throw ModelLibraryError.download("Fixture file missing") }
        try ModelDirectory.write(value.subdata(in: Int(range.start)..<Int(range.end + 1)), to: descriptor)
        guard fsync(descriptor) == 0 else { throw ModelDirectory.failure("Fixture fsync") }
    }
    func clearFailure() { transient = false }
    func openGate() { gated = false; let pending = waiters; waiters = []; for waiter in pending { waiter.resume() } }
}
private final class FixtureClock: Sendable {
    private struct State {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var waits: [UUID: (Date, CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<UUID> = []
    }
    private let state = Mutex(State())
    var now: Date { state.withLock { $0.now } }
    func advance(to date: Date) {
        let ready = state.withLock { value in
            value.now = date
            let ids = value.waits.filter { $0.value.0 <= date }.map(\.key)
            return ids.compactMap { value.waits.removeValue(forKey: $0)?.1 }
        }
        for waiter in ready { waiter.resume() }
    }
    func sleep(until date: Date) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { value -> Int in
                    if value.cancelled.remove(id) != nil { return -1 }
                    if date <= value.now { return 1 }
                    value.waits[id] = (date, continuation); return 0
                }
                if result == -1 { continuation.resume(throwing: CancellationError()) }
                if result == 1 { continuation.resume() }
            }
        } onCancel: {
            let waiter = self.state.withLock { value -> CheckedContinuation<Void, any Error>? in
                if let waiter = value.waits.removeValue(forKey: id)?.1 { return waiter }
                value.cancelled.insert(id); return nil
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

extension DownloadManagementTests {
    @Test(arguments: [408, 429, 500, 502, 503, 504, 404, 401, 403])
    func realHTTPClassification(status: Int) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let server = try await LoopbackServer(f, mode: "http-\(status)")
        let output = f.root.appendingPathComponent("http-output")
        let fd = Darwin.open(output.path, O_RDWR | O_CREAT | O_EXCL, 0o600); defer { Darwin.close(fd) }
        do {
            try await URLSessionModelRangeTransport(allowsLocalHTTP: true).download(.init(url: server.url.appendingPathComponent("weights/payload.bin"), start: 0, end: 4095, total: 4096), to: fd)
            Issue.record("Expected classified rejection")
        } catch {
            if [408, 429, 500, 502, 503, 504].contains(status) {
                let temporary = try #require(error as? ModelTransientDownloadError)
                #expect(temporary.status == status)
                #expect(try #require(temporary.retryAfter).timeIntervalSinceNow > 110)
            } else { #expect(error is ModelLibraryError) }
        }
        #expect(try Data(contentsOf: output).isEmpty)
    }
    @Test(arguments: [false, true])
    func actualEngineAdmissionPinsThroughCancelAndAuthoritativeOutcome(unconfirmed: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        let id = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        let reference = try await library.resolve(id), base = FixtureInferenceEngine()
        let engine = ModelLibraryInferenceEngine(base: base, library: library)
        let request = InferenceRequest(model: reference, input: .image(.init(prompt: "fixture", width: 512, height: 512, steps: 4, guidanceScale: 1, seed: 1)))
        let run = try await engine.submit(request, backendID: "fixture")
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        await run.cancel()
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        let expected: RunOutcome = unconfirmed ? .failed(.resourceCleanupUnconfirmed("fixture")) : .cancelled
        await base.finish(expected)
        #expect(await run.outcome() == expected)
        if unconfirmed {
            #expect(await library.snapshot().records[0].activeLeaseCount == 1)
            await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        } else {
            #expect(await library.snapshot().records[0].activeLeaseCount == 0)
            try await library.unregister(id)
            await #expect(throws: ModelLibraryError.self) { try await engine.submit(request, backendID: "fixture") }
            #expect(await base.submissions == 1)
            try await library.shutdown()
        }
    }

    @Test(arguments: [false, true])
    func managedPressureRetryReacquiresTheSameInstallation(removed: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        let id = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        let reference = try await library.resolve(id)
        let request = InferenceRequest(model: reference, input: .text(.init(prompt: "fixture")),
                                       loadingSelection: .automatic)
        let base = FixtureInferenceEngine(offersPressureRetry: true)
        let engine = ModelLibraryInferenceEngine(base: base, library: library)
        let first = try await engine.submit(request, backendID: "fixture")
        await base.finish(.failed(.memoryPressureStopped))
        #expect(await first.outcome() == .failed(.memoryPressureStopped))
        let retry = try #require(await first.pressureRetry())
        try retry.plan.validateSemantics(original: request)
        if removed {
            try await library.unregister(id)
            await #expect(throws: ModelLibraryError.self) { _ = try await retry.start() }
            #expect(await base.submissions == 1)
        } else {
            let second = try await retry.start()
            #expect(await library.snapshot().records[0].activeLeaseCount == 1)
            await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
            await base.finish(.cancelled)
            #expect(await second.outcome() == .cancelled)
            #expect(await library.snapshot().records[0].activeLeaseCount == 0)
        }
        try await library.shutdown()
    }
}

extension DownloadManagementTests {
    // Change only the closed reader's index. Use IDs rather than assuming save order.
    private func r51OrderReader(_ f: LibraryFixture, first: ModelID, second: ModelID) throws {
        struct Row: Decodable {
            struct Record: Decodable { let id: ModelID }
            let record: Record
        }
        let index = f.r51ReaderState.appendingPathComponent("index.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var rows = try #require(json["records"] as? [[String: Any]])
        func ids() throws -> [ModelID] {
            let bytes = try JSONSerialization.data(withJSONObject: rows)
            return try JSONDecoder().decode([Row].self, from: bytes).map { $0.record.id }
        }
        if try ids() == [second, first] { rows.reverse() }
        let ordered = try ids()
        try #require(ordered == [first, second])
        json["records"] = rows
        try JSONSerialization.data(withJSONObject: json).write(to: index, options: .atomic)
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
            for _ in 0..<600 {
                if FileManager.default.fileExists(atPath: ready.path) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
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
        for _ in 0..<600 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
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

    @discardableResult
    private func r51ExpectRejected(_ reference: ModelReference, by engine: any InferenceEngine,
                                   base: FixtureInferenceEngine, scenario: String) async throws -> String? {
        let before = await base.submissions
        let request = InferenceRequest(model: reference, input: .text(.init(prompt: "fixture")))
        do {
            let unexpected = try await engine.submit(request, backendID: "fixture")
            Issue.record("Unexpected admission for \(scenario)")
            await base.finish(.cancelled)
            _ = await unexpected.outcome()
        } catch let error as ModelLibraryError {
            let code = try #require(error.presentation.code)
            #expect(!code.isEmpty)
            print("r51 \(scenario) rejected: \(code)")
            #expect(await base.submissions == before)
            return code
        }
        #expect(await base.submissions == before)
        return nil
    }

    @Test(arguments: [false, true])
    func r51ForeignOldAndAmbiguousReferencesCannotBorrowB(bFirst: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        try await f.r51InstallForeignSource()
        let (a, old) = try await f.r51ExpireForeignGrant(scenario: "differentVolume")
        let b: ModelID
        do {
            let reader = try await f.r51OpenReader()
            b = try await f.r51RegisterForeign(in: reader)
            try #require(a != b)
            try await reader.shutdown()
        }
        try r51OrderReader(f, first: bFirst ? b : a, second: bFirst ? a : b)
        let reader = try await f.r51OpenReader()
        let base = FixtureInferenceEngine()
        let engine = ModelLibraryInferenceEngine(base: base, library: reader)
        let lease = try await reader.acquire(b)
        let reference = lease.reference
        let legacy = ModelReference(directory: old.directory, revision: old.revision)
        #expect(legacy == ModelReference(directory: reference.directory, revision: reference.revision))
        // An existing B lease must not resolve an old checkpoint's ambiguity.
        let held = try await r51ExpectRejected(legacy, by: engine, base: base, scenario: "ambiguous while held")
        await reader.release(lease)
        try await r51ExpectRejected(old, by: engine, base: base, scenario: "old A")
        let idle = try await r51ExpectRejected(legacy, by: engine, base: base, scenario: "ambiguous while idle")
        #expect(held == "modelManagement.multipleFiles" && idle == held)
        var nonFile = URLComponents()
        nonFile.scheme = "https"; nonFile.host = "example.invalid"; nonFile.path = reference.directory.path
        for id in [b.rawValue, nil] {
            let invalid = ModelReference(directory: try #require(nonFile.url), revision: reference.revision, installationID: id)
            let code = try await r51ExpectRejected(invalid, by: engine, base: base, scenario: "non-local URL")
            #expect(code == "model.failure.absoluteDirectoryRequired")
        }
        try await reader.unregister(b)
        try await r51ExpectRejected(reference, by: engine, base: base, scenario: "revoked B")
        #expect(await base.submissions == 0)
        let snapshot = await reader.snapshot()
        #expect(Set(snapshot.records.map(\.id)) == Set([a, b]))
        #expect(snapshot.records.allSatisfy { $0.activeLeaseCount == 0 })
        try await reader.shutdown()
    }

    @Test func r51UniqueForeignReferenceAllowsLegacyButRejectsWrongRevisionAndPrivateSibling() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        try await f.r51InstallForeignSource()
        let reader = try await f.r51OpenReader()
        let id = try await f.r51RegisterForeign(in: reader)
        let lease = try await reader.acquire(id)
        let reference = lease.reference
        await reader.release(lease)
        let base = FixtureInferenceEngine()
        let engine = ModelLibraryInferenceEngine(base: base, library: reader)
        let unknown = reference.directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try f.writeModel(at: unknown)
        try await r51ExpectRejected(.init(directory: unknown, revision: reference.revision),
                                    by: engine, base: base, scenario: "unknown private path")
        try await r51ExpectRejected(.init(directory: reference.directory, revision: "wrong"),
                                    by: engine, base: base, scenario: "wrong revision")
        try await r51ExpectRejected(.init(directory: reference.directory, revision: reference.revision,
            installationID: UUID()), by: engine, base: base, scenario: "unrecognized installation")
        try await r51ExpectRejected(.init(directory: unknown, revision: reference.revision,
            installationID: id.rawValue), by: engine, base: base, scenario: "installation path mismatch")
        try await r51ExpectRejected(.init(directory: reference.directory, revision: "unrelated",
            installationID: id.rawValue), by: engine, base: base, scenario: "installation revision mismatch")
        let legacy = ModelReference(directory: reference.directory, revision: reference.revision)
        #expect(reference != legacy)
        for model in [legacy, reference] {
            let request = InferenceRequest(model: model, input: .text(.init(prompt: "fixture")))
            let run = try await engine.submit(request, backendID: "fixture")
            #expect(await reader.snapshot().records.first { $0.id == id }?.activeLeaseCount == 1)
            await base.finish(.cancelled)
            #expect(await run.outcome() == .cancelled)
            #expect(await reader.snapshot().records.first { $0.id == id }?.activeLeaseCount == 0)
        }
        #expect(await base.submissions == 2)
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

    @Test func r51PreparedExecutionPinsChildWithDerivedRevision() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f)
        let revision = try preparedRevision(raw)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        let parent = try await library.registerExisting(at: f.source, catalogID: raw.id)
        let output = try await library.prepareVideo(parent, in: f.destination)
        let inventory = await library.snapshot()
        let child = try #require(inventory.resources.first { $0.control.role == .execution })
        #expect(child.control.parentResourceID?.modelID == parent)
        try await library.registerPreparedResource(child.id) { url in .init(directory: url, revision: revision) }
        let lease = try await library.acquire(child.record.id)
        #expect(lease.reference.revision == revision && lease.reference.directory.path == output.path)
        await library.release(lease)
        let base = FixtureInferenceEngine()
        let engine = ModelLibraryInferenceEngine(base: base, library: library)
        let request = InferenceRequest(model: lease.reference, input: .text(.init(prompt: "fixture")))
        let run = try await engine.submit(request, backendID: "fixture")
        #expect(await base.requests.first?.model == lease.reference)
        let held = await library.snapshot()
        #expect(held.records.first { $0.id == parent }?.activeLeaseCount == 0)
        #expect(held.records.first { $0.id == child.record.id }?.activeLeaseCount == 1)
        await base.finish(.cancelled)
        #expect(await run.outcome() == .cancelled)
        #expect(await library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        try await library.shutdown()
    }

    @Test(arguments: ["unchanged", "revoked", "replaced", "removedThenReplaced"])
    func r51ForeignPressureRetryRequiresOriginalInstallation(change: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        try await f.r51InstallForeignSource()
        let reader = try await f.r51OpenReader()
        let b = try await f.r51RegisterForeign(in: reader)
        let lease = try await reader.acquire(b)
        let request = InferenceRequest(model: lease.reference, input: .text(.init(prompt: "fixture")),
                                       loadingSelection: .automatic)
        await reader.release(lease)
        let base = FixtureInferenceEngine(offersPressureRetry: true)
        let engine = ModelLibraryInferenceEngine(base: base, library: reader)
        let first = try await engine.submit(request, backendID: "fixture")
        #expect(await base.requests.first?.model == lease.reference)
        #expect(await reader.snapshot().records.first { $0.id == b }?.activeLeaseCount == 1)
        await base.finish(.failed(.memoryPressureStopped))
        #expect(await first.outcome() == .failed(.memoryPressureStopped))
        #expect(await reader.snapshot().records.first { $0.id == b }?.activeLeaseCount == 0)
        let retry = try #require(await first.pressureRetry())
        try retry.plan.validateSemantics(original: request)
        #expect(retry.plan.request.model == lease.reference)
        if change == "unchanged" {
            let second = try await retry.start()
            #expect(await base.submissions == 2)
            #expect(await base.requests.last?.model == lease.reference)
            #expect(await reader.snapshot().records.first { $0.id == b }?.activeLeaseCount == 1)
            await base.finish(.cancelled)
            #expect(await second.outcome() == .cancelled)
        } else {
            if change == "revoked" {
                try await reader.unregister(b)
            } else {
                // Also test with C as the only remaining row, so a stale first
                // match or a blanket ambiguity check cannot hide a retry onto C.
                if change == "removedThenReplaced" { try await reader.remove(b) }
                // A byte-identical replacement has a new inode at the same path.
                let leaf = lease.reference.directory.appendingPathComponent("weights/payload.bin")
                try Data(contentsOf: leaf).write(to: leaf, options: .atomic)
                let c = try await f.r51RegisterForeign(in: reader)
                try #require(c != b)
                if change == "removedThenReplaced" {
                    #expect(await reader.snapshot().records.map(\.id) == [c])
                }
                let replacement = try await reader.acquire(c)
                #expect(replacement.reference.directory.path == lease.reference.directory.path)
                #expect(replacement.reference.revision == lease.reference.revision)
                #expect(replacement.reference != lease.reference)
                await reader.release(replacement)
            }
            do {
                let unexpected = try await retry.start()
                Issue.record("Retry ran after its installation was revoked or replaced")
                await base.finish(.cancelled)
                _ = await unexpected.outcome()
            } catch let error as ModelLibraryError {
                #expect(error.presentation.code?.isEmpty == false)
            }
            #expect(await base.submissions == 1)
        }
        #expect(await reader.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        try await reader.shutdown()
    }
}

private actor FixtureInferenceEngine: InferenceEngine {
    let offersPressureRetry: Bool
    init(offersPressureRetry: Bool = false) { self.offersPressureRetry = offersPressureRetry }
    private(set) var requests: [InferenceRequest] = []
    var submissions: Int { requests.count }
    var outcome: RunOutcome?
    var waiters: [CheckedContinuation<RunOutcome, Never>] = []
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        requests.append(request)
        outcome = nil
        let record = InferenceExecutionRecord(request: request,
            backend: .init(id: backendID, version: "fixture", capabilities: [request.input.capability]), budget: 1024)
        let plan: InferenceExecutionPlan? = offersPressureRetry && submissions == 1
            ? .init(request: try request.lowMemoryRequest(method: .layered), method: .layered,
                    strategyVersion: 1, modelIdentityToken: "fixture-seal") : nil
        return .init(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {},
                     outcome: { await self.result() }, executionRecord: { record }, pressureRetry: {
            plan.map { plan in
                InferencePressureRetry(plan: plan) { try await self.submit(plan.request, backendID: backendID) }
            }
        })
    }
    func result() async -> RunOutcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiters.append($0) }
    }
    func finish(_ result: RunOutcome) { outcome = result; let waiting = waiters; waiters = []; for waiter in waiting { waiter.resume(returning: result) } }
}

extension DownloadManagementTests {
    @Test(arguments: ["migration.backup", "state.beforeWrite", "state.afterRename", "unknown", "corrupt"])
    func failedMigrationNeverCreatesAnEmptyReplacement(point: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        var owner: ModelLibrary? = try await f.library()
        _ = try await owner!.registerExisting(at: f.source, catalogID: f.entry.id)
        try await owner!.shutdown(); owner = nil
        let index = f.state.appendingPathComponent("index.json")
        var original = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        original["schemaVersion"] = point == "unknown" ? 99 : 1
        original.removeValue(forKey: "downloads"); original.removeValue(forKey: "queueState")
        let bytes = point == "corrupt" ? Data("not JSON".utf8) : try JSONSerialization.data(withJSONObject: original, options: [.sortedKeys])
        try bytes.write(to: index)
        let fault = FixtureFault(); fault.arm(point)
        await #expect(throws: (any Error).self) { try await self.library(f, transport: FixtureTransfer(f.contents), fault: fault) }
        if point != "state.afterRename" { #expect(try Data(contentsOf: index) == bytes) }
        else {
            #expect(try Data(contentsOf: f.state.appendingPathComponent("index.v1.backup.json")) == bytes)
            fault.clear()
            let recovered = try await self.library(f, transport: FixtureTransfer(f.contents))
            #expect(await recovered.snapshot().resources.count == 1)
            try await recovered.shutdown()
        }
    }
    @Test func invalidRetryCounterIsRejectedWithoutChangingIndex() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await self.library(f, transport: transfer)
        try await owner!.configureRoot(at: f.destination)
        _ = try await owner!.enqueueDownloads([f.entry.id])
        _ = try await wait(owner!) { $0.downloads[0].state == .completed }
        try await owner!.shutdown(); owner = nil
        let index = f.state.appendingPathComponent("index.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var tasks = try #require(object["downloads"] as? [[String: Any]])
        tasks[0]["automaticRetries"] = -1; object["downloads"] = tasks
        let bytes = try JSONSerialization.data(withJSONObject: object); try bytes.write(to: index)
        await #expect(throws: (any Error).self) { try await self.library(f, transport: transfer) }
        #expect(try Data(contentsOf: index) == bytes)
    }
    @Test func networkAndSaveDiagnosticsAreBothRetainedAndBlockDispatch() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), clock = FixtureClock(), transfer = FixtureTransfer(f.contents, gated: true, transient: true)
        let library = try await self.library(f, transport: transfer, catalog: [entry(f, id: "a", single: true), entry(f, id: "b", single: true)], fault: fault, clock: clock)
        try await library.configureRoot(at: f.destination)
        _ = try await library.enqueueDownloads(["a", "b"])
        fault.arm("completion.beforeWrite"); await transfer.openGate()
        let failed = try await wait(library) { $0.queueError != nil }
        #expect(failed.downloads[0].firstError?.contains("503") == true)
        #expect(failed.downloads[0].firstErrorCode == "model.failure.temporaryServer")
        #expect(failed.downloads[0].firstErrorArguments == ["status": "503"])
        #expect(failed.queueErrorCode == "model.failure.queueStateSaveFailed")
        #expect(failed.queueError?.contains("Injected") == true)
        #expect(failed.downloads[1].attempts == 0)
        clock.advance(to: clock.now.addingTimeInterval(300))
        try await Task.sleep(for: .milliseconds(40)); #expect(await transfer.requests == 1)
        fault.clear(); try await library.shutdown()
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
    @Test func hundredResourcesSnapshotDoesNotChangeIndexOrRegistration() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library()
        for index in 0..<100 {
            let source = f.root.appendingPathComponent("copy-\(index)")
            try f.writeModel(at: source)
            let id = try await library.registerExisting(at: source, catalogID: f.entry.id)
            if index % 2 == 0 { try await library.unregister(id) }
        }
        let path = f.state.appendingPathComponent("index.json"), before = try Data(contentsOf: path)
        let start = Date()
        for _ in 0..<20 { #expect(await library.snapshot().resources.count == 100) }
        print("DOWNLOAD-MANAGEMENT snapshot 100 resources x20 seconds=\(Date().timeIntervalSince(start))")
        #expect(try Data(contentsOf: path) == before)
        #expect(await library.snapshot().records.filter { $0.registrationState == .registered }.count == 50)
        try await library.shutdown()
    }
}


extension DownloadManagementTests {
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
    @Test(arguments: [false, true])
    func retryTimerCannotWakePausedOrCancelledTask(cancel: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let clock = FixtureClock(), transfer = FixtureTransfer(f.contents, transient: true)
        let library = try await self.library(f, transport: transfer, catalog: [entry(f, id: "retry", single: true)], clock: clock)
        try await library.configureRoot(at: f.destination)
        let task = try await library.enqueueDownloads(["retry"])[0]
        _ = try await wait(library) { $0.downloads[0].state == .waitingRetry }
        if cancel { try await library.cancelDownload(task.id) } else { try await library.pauseDownload(task.id) }
        let count = await transfer.requests
        clock.advance(to: clock.now.addingTimeInterval(60))
        try await Task.sleep(for: .milliseconds(40))
        #expect(await transfer.requests == count)
        #expect(await library.snapshot().downloads[0].state == (cancel ? .cancelled : .paused))
        try await library.shutdown()
    }
}


extension DownloadManagementTests {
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
}

// DDM finite independent review regression — append in this existing test file
// so its private fixtures are reused. These are macOS service tests, not GUI tests.
extension DownloadManagementTests {
    @Test(arguments: [false, true])
    func independentReviewRebindingDrainsThenSchedulesQueuedDownload(validatorFails: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = ModelCatalogEntry(id: "minimax-h3-fl2va-bf16", title: "H3 fixture",
            repository: "fixture/model", revision: "42ed227ee7df40d41602854ae760620d6eb651fe",
            files: f.entry.files, workflowProfileID: "d.video.minimax-h3-fl2va-bf16-full-v1",
            preparation: .required).testInventory()
        let transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer,
            catalog: [raw, entry(f, id: "queued-after-rebind")])
        try await library.configureRoot(at: f.destination)
        let parent = try await library.registerExisting(at: f.source, catalogID: raw.id)
        let output = try await library.prepareVideo(parent, in: f.destination)
        let initial = await library.snapshot()
        let prepared = try #require(initial.resources.first { $0.control.role == .execution })
        let gate = IndependentReviewValidationGate()
        let relocating = Task {
            try await library.rebind(prepared.record.id, to: output) { url in
                await gate.enter()
                if validatorFails { throw ModelLibraryError.integrity("Independent review validator rejection") }
                return ModelReference(directory: url,
                    revision: "minimax-h3-fl2va-bf16-full-v1@" + raw.revision)
            }
        }
        do {
            try await gate.waitUntilEntered()
            let queued = try await library.enqueueDownloads(["queued-after-rebind"])[0]
            let during = await library.snapshot()
            #expect(during.queueState == .running)
            #expect(during.downloads.first { $0.id == queued.id }?.attempts == 0)
            #expect(await transfer.requests == 0)
            await gate.open()
            if validatorFails {
                await #expect(throws: ModelLibraryError.self) { try await relocating.value }
            } else {
                try await relocating.value
            }
            // No extra enqueue/resume/refresh-side-effect may be needed to wake it.
            let done = try await wait(library) { snapshot in
                snapshot.downloads.first { $0.id == queued.id }?.state == .completed
            }
            #expect(done.downloads.first { $0.id == queued.id }?.attempts == 1)
            #expect(done.resources.first { $0.id == queued.resourceID }?.record.registrationState == .unregistered)
            #expect(await transfer.maximumActive <= 2)
            try await library.shutdown()
        } catch {
            await gate.open()
            relocating.cancel()
            _ = try? await relocating.value
            try? await library.shutdown()
            throw error
        }
    }

    @Test(arguments: [ModelDownloadPostAction.filesOnly, .register], [false, true])
    func independentReviewRestartPreservesIntentWithoutHistoryResurrection(
        intent: ModelDownloadPostAction, clearHistory: Bool
    ) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let server = try await LoopbackServer(f, mode: "corrupt")
        let library = try await f.library(server: server)
        try await library.configureRoot(at: f.destination)
        let task = try await library.enqueueDownloads([f.entry.id], postAction: intent)[0]
        _ = try await wait(library) { $0.downloads.first?.state == .failed }
        if clearHistory { try await library.clearDownloadHistory([task.id]) }
        try server.setMode("valid")
        try await library.restart(task.resourceID.modelID)
        let done = try await wait(library) { $0.downloads.last?.state == .completed }
        let expectedIntent: ModelDownloadPostAction = clearHistory ? .filesOnly : intent
        #expect(done.downloads.last?.postAction == expectedIntent)
        #expect(done.resources.first { $0.id == task.resourceID }?.record.registrationState ==
            (expectedIntent == .register ? .registered : .unregistered))
        #expect(done.resources.first { $0.id == task.resourceID }?.control.fileState == .verified)
        if clearHistory { #expect(!done.downloads.contains { $0.id == task.id }) }
        try await library.shutdown()
    }

    @Test func independentReviewFailedRegistrationRollsBackSuccessEvent() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer, fault: fault)
        try await library.configureRoot(at: f.destination)
        _ = try await library.enqueueDownloads([f.entry.id], postAction: .filesOnly)
        let complete = try await wait(library) { $0.downloads.first?.state == .completed }
        let before = try #require(complete.resources.first)
        fault.arm("registration.beforeWrite")
        await #expect(throws: (any Error).self) { try await library.registerResource(before.id) }
        let after = try #require(await library.snapshot().resources.first)
        #expect(after.record.registrationState == .unregistered)
        #expect(after.control.events == before.control.events)
        fault.clear()
        // An unrelated successful write must not persist the failed command's event.
        try await library.resumeQueue()
        let index = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: f.state.appendingPathComponent("index.json"))) as? [String: Any])
        let rows = try #require(index["records"] as? [[String: Any]])
        let control = try #require(rows.first?["control"] as? [String: Any])
        let events = try #require(control["events"] as? [[String: Any]])
        #expect(events.count == before.control.events.count)
        #expect(!events.contains { $0["action"] as? String == "registered" })
        try await library.shutdown()
    }
}

private actor IndependentReviewValidationGate {
    private var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        entered = true
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func waitUntilEntered() async throws {
        for _ in 0..<500 {
            if entered { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ModelLibraryError.storage("Independent review validation gate timed out")
    }
    func open() {
        released = true
        let pending = waiters; waiters = []
        for waiter in pending { waiter.resume() }
    }
}

extension DownloadManagementTests {
    @Test(arguments: ["paused", "shutdown", "saveError"])
    func finiteReviewRebindRespectsNewerQueueGates(decision: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = ModelCatalogEntry(id: "minimax-h3-fl2va-bf16", title: "H3 fixture",
            repository: "fixture/model", revision: "42ed227ee7df40d41602854ae760620d6eb651fe",
            files: f.entry.files, workflowProfileID: "d.video.minimax-h3-fl2va-bf16-full-v1", preparation: .required).testInventory()
        let transfer = FixtureTransfer(f.contents), fault = FixtureFault()
        var owner: ModelLibrary? = try await self.library(f, transport: transfer,
            catalog: [raw, entry(f, id: "waiting")], fault: fault)
        do {
            let library = try #require(owner)
            try await library.configureRoot(at: f.destination)
            let parent = try await library.registerExisting(at: f.source, catalogID: raw.id)
            let output = try await library.prepareVideo(parent, in: f.destination)
            let prepared = try #require(await library.snapshot().resources.first { $0.control.role == .execution })
            let gate = IndependentReviewValidationGate()
            let relocating = Task {
                try await library.rebind(prepared.record.id, to: output) { url in
                    await gate.enter()
                    return ModelReference(directory: url, revision: "minimax-h3-fl2va-bf16-full-v1@" + raw.revision)
                }
            }
            var closing: Task<Void, any Error>?
            do {
                try await gate.waitUntilEntered()
                let task = try await library.enqueueDownloads(["waiting"])[0]
                if decision == "paused" { try await library.pauseQueue() }
                if decision == "shutdown" {
                    closing = Task { try await library.shutdown() }
                    _ = try await wait(library) { $0.queueState == .waitingForResume }
                }
                if decision == "saveError" {
                    fault.arm("state.beforeWrite")
                    await #expect(throws: (any Error).self) { try await library.resumeQueue() }
                    fault.clear()
                }
                await gate.open()
                if decision == "shutdown" { await #expect(throws: ModelLibraryError.self) { try await relocating.value } }
                else { try await relocating.value }
                try await closing?.value
                let done = await library.snapshot()
                #expect(done.downloads.first { $0.id == task.id }?.attempts == 0)
                #expect(await transfer.requests == 0)
                #expect(done.queueState == (decision == "paused" ? .paused : decision == "shutdown" ? .waitingForResume : .running))
                if decision == "saveError" { #expect(done.queueError != nil) }
                if decision != "shutdown" {
                    try await library.resumeQueue()
                    _ = try await wait(library) { $0.downloads.first?.state == .completed }
                    try await library.shutdown()
                }
            } catch {
                fault.clear(); await gate.open(); relocating.cancel()
                _ = try? await relocating.value; _ = try? await closing?.value
                try? await library.shutdown(); throw error
            }
        }
        owner = nil
        if decision == "shutdown" {
            let cold = try await self.library(f, transport: transfer, catalog: [raw, entry(f, id: "waiting")])
            #expect(await cold.snapshot().queueState == .waitingForResume)
            #expect(await transfer.requests == 0)
            try await cold.shutdown()
        }
    }

    @Test func finiteReviewPublishedRegistrationIsRetainedAfterSyncFailure() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await self.library(f, transport: transfer, fault: fault)
        do {
            let library = try #require(owner)
            try await library.configureRoot(at: f.destination)
            _ = try await library.enqueueDownloads([f.entry.id])
            let before = try await wait(library) { $0.downloads.first?.state == .completed }
            let resource = try #require(before.resources.first)
            fault.arm("registration.afterRename")
            await #expect(throws: ModelAtomicWriteError.self) { try await library.registerResource(resource.id) }
            let after = await library.snapshot()
            #expect(after.resources.first?.record.registrationState == .registered)
            #expect(after.resources.first?.control.events.last?.action == "registered")
            #expect(after.queueError != nil)
            #expect(after.resources.first?.control.events.count == resource.control.events.count + 1)
            fault.clear()
            let index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.state.appendingPathComponent("index.json"))) as? [String: Any])
            let rows = try #require(index["records"] as? [[String: Any]])
            #expect((rows.first?["record"] as? [String: Any])?["registrationState"] as? String == "registered")
            let control = try #require(rows.first?["control"] as? [String: Any])
            #expect((control["events"] as? [[String: Any]])?.last?["action"] as? String == "registered")
            let directory = try #require(resource.record.directory)
            for (path, bytes) in f.contents { #expect(try Data(contentsOf: directory.appendingPathComponent(path)) == bytes) }
            // Cold-read the published index; do not let shutdown rewrite it first.
        }
        owner = nil
        let cold = try await self.library(f, transport: transfer, fault: fault)
        #expect(await cold.snapshot().resources.first?.record.registrationState == .registered)
        #expect(await cold.snapshot().resources.first?.control.events.last?.action == "registered")
        try await cold.shutdown()
    }
}

// Approved download-manager commands: exact attempt, queue scope, durable intent.
extension DownloadManagementTests {
    @Test(arguments: [false, true])
    func lateStopFromEarlierAutomaticRetryCannotTouchSameRow(cancel: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let clock = FixtureClock(), transfer = FixtureTransfer(f.contents, transient: true)
        let library = try await self.library(f, transport: transfer, catalog: [entry(f, id: "retry", single: true)], clock: clock)
        try await library.configureRoot(at: f.destination)
        _ = try await library.enqueueDownloads(["retry"])
        let first = try await wait(library) { $0.downloads[0].state == .waitingRetry }.downloads[0]
        clock.advance(to: try #require(first.earliestRetry))
        let second = try await wait(library) { $0.downloads[0].state == .waitingRetry && $0.downloads[0].attempts == 2 }
        let current = second.downloads[0]
        #expect(first.id == current.id && first.attemptID != current.attemptID && first.generation != current.generation)
        await #expect(throws: ModelLibraryError.self) {
            try await library.pauseDownload(first.id, expected: .init(first))
        }
        await #expect(throws: ModelLibraryError.self) {
            try await library.cancelDownload(first.id, keepPartial: false, expected: .init(first))
        }
        await #expect(throws: ModelLibraryError.self) {
            try await library.deleteDownload(first.id, expectedGeneration: current.generation, cleanupPartial: true, expected: .init(first))
        }
        #expect(await library.snapshot() == second)
        if cancel { try await library.cancelDownload(current.id, expected: .init(current)) }
        else { try await library.pauseDownload(current.id, expected: .init(current)) }
        clock.advance(to: clock.now.addingTimeInterval(60))
        #expect(await library.snapshot().downloads[0].state == (cancel ? .cancelled : .paused))
        #expect(await transfer.requests == 2)
        try await library.shutdown()
    }

    @Test func heldResumeRejectsOldMovePauseAndRetryEvenBeforeDispatch() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer, catalog: [entry(f, id: "a"), entry(f, id: "b")])
        try await library.configureRoot(at: f.destination)
        try await library.pauseQueue()
        let original = try await library.enqueueDownloads(["a", "b"])[0]
        try await library.pauseDownload(original.id, expected: .init(original))
        let paused = await library.snapshot().downloads[0]
        let queued = try await library.continueDownload(paused.id, expectedGeneration: paused.generation,
                                                        queueOnly: true, expected: .init(paused))
        #expect(queued.id == original.id && queued.state == original.state && queued.generation != original.generation)
        await #expect(throws: ModelLibraryError.self) {
            try await library.moveWaitingDownload(original.id, before: nil, expected: .init(original))
        }
        await #expect(throws: ModelLibraryError.self) {
            try await library.pauseDownload(original.id, expected: .init(original))
        }
        var wrongAttempt = queued
        wrongAttempt.attemptID = UUID()
        let stale = ModelLibrary.DownloadCommand(wrongAttempt)
        await #expect(throws: ModelLibraryError.self) {
            try await library.cancelDownload(queued.id, expected: stale)
        }
        #expect(await library.snapshot().downloads.first == queued)
        try await library.pauseDownload(queued.id, expected: .init(queued))
        let before = await library.snapshot()
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.continueDownload(paused.id, expectedGeneration: queued.generation, expected: .init(paused))
        }
        #expect(await library.snapshot() == before)
        try await library.cancelDownload(queued.id, expected: .init(before.downloads[0]))
        #expect(await library.snapshot().downloads[0].state == .cancelled)
        #expect(await transfer.requests == 0)
        try await library.shutdown()
    }

    @Test func staleQueueOnlyRowCannotStartTransferAfterResume() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer, catalog: [entry(f, id: "a")])
        try await library.configureRoot(at: f.destination)
        try await library.pauseQueue()
        let tasks = try await library.enqueueDownloads(["a"], startIfIdle: false)
        let row = try #require(tasks.first)
        try await library.cancelDownload(row.id)
        let held = await library.snapshot().queueState != .running
        #expect(held)
        try await library.resumeQueue(includePaused: true)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.continueDownload(row.id, expectedGeneration: row.generation, queueOnly: held)
        }
        #expect(await library.snapshot().downloads.count == 1)
        #expect(await transfer.requests == 0)
        try await library.shutdown()
    }

    @Test func managerSingleResumePreservesPausedQueueAndRegistrationAcrossAttempts() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer, catalog: [entry(f, id: "a"), entry(f, id: "b"), entry(f, id: "c")])
        try await library.configureRoot(at: f.destination)
        try await library.pauseQueue()
        let tasks = try await library.enqueueDownloads(["a", "b", "c"], postAction: .register, startIfIdle: false)
        try await library.pauseDownload(tasks[0].id)
        try await library.pauseDownload(tasks[1].id)
        try await library.cancelDownload(tasks[2].id)
        let resumed = try await library.continueDownload(tasks[0].id, expectedGeneration: tasks[0].generation)
        #expect(resumed.id == tasks[0].id && resumed.postAction == .register)
        #expect(await library.snapshot().queueState == .paused)
        #expect(await library.snapshot().downloads[1].state == .paused)
        #expect(await transfer.requests == 0)
        try await library.resumeQueue(includePaused: true)
        let done = try await wait(library) { $0.downloads.prefix(2).allSatisfy { $0.state == .completed } }
        #expect(done.downloads[2].state == .cancelled && done.downloads[2].attempts == 0)
        #expect(done.resources.prefix(2).allSatisfy { $0.record.registrationState == .registered })
        try await library.pauseQueue()
        let restarted = try await library.continueDownload(tasks[2].id, expectedGeneration: tasks[2].generation)
        #expect(restarted.id != tasks[2].id && restarted.resourceID == tasks[2].resourceID && restarted.postAction == .register)
        #expect(await library.snapshot().queueState == .paused)
        #expect(await library.snapshot().downloads.first { $0.id == tasks[2].id }?.state == .cancelled)
        try await library.shutdown()
    }

    @Test func managerStaleAttemptCannotRestartOrEraseNewerPartial() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents), library = try await self.library(f, transport: transfer)
        try await library.configureRoot(at: f.destination); try await library.pauseQueue()
        let old = try await library.enqueueDownloads([f.entry.id], postAction: .register, startIfIdle: false)[0]
        try await library.cancelDownload(old.id)
        let next = try await library.continueDownload(old.id, expectedGeneration: old.generation)
        try await library.cancelDownload(next.id)
        await #expect(throws: ModelLibraryError.self) { try await library.restartDownload(old.id, expectedGeneration: old.generation) }
        await #expect(throws: ModelLibraryError.self) { try await library.deleteDownload(old.id, expectedGeneration: old.generation, cleanupPartial: true) }
        #expect(await library.snapshot().downloads.count == 2)
        #expect(await library.snapshot().resources[0].control.fileState == .partial)
        try await library.deleteDownload(old.id, expectedGeneration: old.generation)
        #expect(await library.snapshot().downloads.map(\.id) == [next.id])
        #expect(await library.snapshot().resources[0].control.fileState == .partial)
        try await library.deleteDownload(next.id, expectedGeneration: next.generation, cleanupPartial: true)
        #expect(await library.snapshot().downloads.isEmpty)
        #expect(await library.snapshot().resources[0].control.fileState == .deleted)
        #expect(await transfer.requests == 0)
        try await library.shutdown()
    }

    @Test func managerCompletedFileSurvivesStaleCleanupAndRecordDeletion() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await self.library(f, transport: FixtureTransfer(f.contents))
        try await library.configureRoot(at: f.destination)
        let requested = try await library.enqueueDownloads([f.entry.id])[0]
        let done = try await wait(library) { $0.downloads.first?.state == .completed }
        let completed = try #require(done.downloads.first), resource = try #require(done.resources.first)
        await #expect(throws: ModelLibraryError.self) { try await library.deleteDownload(requested.id, expectedGeneration: requested.generation, cleanupPartial: true) }
        await #expect(throws: ModelLibraryError.self) { try await library.deleteDownload(completed.id, expectedGeneration: completed.generation, cleanupPartial: true) }
        try await library.deleteDownload(completed.id, expectedGeneration: completed.generation)
        #expect(await library.snapshot().downloads.isEmpty)
        #expect(await library.snapshot().resources[0].control.fileState == .verified)
        #expect(try ModelDirectory(try #require(resource.record.directory)).verify(f.entry.files).count == f.entry.files.count)
        try await library.shutdown()
    }

    @Test func managerEnqueueAndSingleResumeFailuresDoNotLeakUncommittedState() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), library = try await self.library(f, transport: FixtureTransfer(f.contents), fault: fault)
        try await library.configureRoot(at: f.destination); try await library.pauseQueue()
        let task = try await library.enqueueDownloads([f.entry.id], postAction: .register, startIfIdle: false)[0]
        try await library.cancelDownload(task.id)
        let before = await library.snapshot()
        fault.arm("state.beforeWrite")
        await #expect(throws: (any Error).self) { try await library.continueDownload(task.id, expectedGeneration: task.generation) }
        #expect(await library.snapshot().downloads == before.downloads)
        #expect(await library.snapshot().queueState == .paused)
        fault.clear()
        let next = try await library.continueDownload(task.id, expectedGeneration: task.generation)
        #expect(next.postAction == .register && next.resourceID == task.resourceID)
        try await library.shutdown()
    }

    @Test func managerRegistrationRetryClearsSecondaryFailureWithoutDownload() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transfer = FixtureTransfer(f.contents, gated: true)
        let library = try await self.library(f, transport: transfer, fault: fault)
        try await library.configureRoot(at: f.destination)
        _ = try await library.enqueueDownloads([f.entry.id], postAction: .register)
        _ = try await wait(library) { $0.downloads.first?.attempts == 1 }
        fault.arm("registration.beforeWrite"); await transfer.openGate()
        let failed = try await wait(library) { $0.downloads.first?.postActionError != nil }
        let task = try #require(failed.downloads.first), count = await transfer.requests
        fault.arm("registration.beforeWrite")
        await #expect(throws: (any Error).self) { try await library.retryDownloadRegistration(task.id, expectedGeneration: task.generation) }
        #expect(await library.snapshot().downloads[0].postActionError != nil)
        #expect(await library.snapshot().resources[0].record.registrationState != .registered)
        fault.clear()
        try await library.retryDownloadRegistration(task.id, expectedGeneration: task.generation, expected: .init(task))
        let registered = await library.snapshot()
        await #expect(throws: ModelLibraryError.self) {
            try await library.retryDownloadRegistration(task.id, expectedGeneration: task.generation, expected: .init(task))
        }
        #expect(await library.snapshot() == registered)
        #expect(await library.snapshot().downloads[0].postActionError == nil)
        #expect(await library.snapshot().downloads[0].postActionErrorCode == nil)
        #expect(await library.snapshot().resources[0].record.registrationState == .registered)
        #expect(await transfer.requests == count)
        try await library.shutdown()
    }
}

extension DownloadManagementTests {
    @Test func managerSingleResumeCannotClearGlobalSavingErrorGate() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents, gated: true), fault = FixtureFault()
        let library = try await self.library(f, transport: transfer, catalog: [entry(f, id: "a"), entry(f, id: "b"), entry(f, id: "c")], fault: fault)
        try await library.configureRoot(at: f.destination)
        let tasks = try await library.enqueueDownloads(["a", "b", "c"])
        _ = try await wait(library) { $0.downloads[0].attempts == 1 }
        try await library.pauseDownload(tasks[2].id)
        fault.arm("state.beforeWrite")
        await #expect(throws: (any Error).self) { try await library.moveWaitingDownload(tasks[1].id, before: nil) }
        fault.clear()
        _ = try await library.continueDownload(tasks[2].id, expectedGeneration: tasks[2].generation)
        #expect(await library.snapshot().queueError != nil)
        await transfer.openGate()
        _ = try await wait(library) { $0.downloads.first { $0.id == tasks[0].id }?.state == .completed }
        #expect(await transfer.requestedRepositories.allSatisfy { $0 == "/fixture/a" })
        #expect(await library.snapshot().downloads.filter { $0.id != tasks[0].id }.allSatisfy { $0.attempts == 0 })
        try await library.resumeQueue(includePaused: true)
        _ = try await wait(library) { $0.downloads.allSatisfy { $0.state == .completed } }
        try await library.shutdown()
    }

    @Test(arguments: ["deleteIntent.afterRename", "deleteResult.beforeWrite", "state.beforeWrite"])
    func managerPartialDeleteCanRecoverWithoutTouchingCompleteFiles(point: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), library = try await self.library(f, transport: FixtureTransfer(f.contents), fault: fault)
        try await library.configureRoot(at: f.destination); try await library.pauseQueue()
        let task = try await library.enqueueDownloads([f.entry.id], startIfIdle: false)[0]
        try await library.cancelDownload(task.id)
        fault.arm(point)
        await #expect(throws: (any Error).self) { try await library.deleteDownload(task.id, expectedGeneration: task.generation, cleanupPartial: true) }
        #expect(await library.snapshot().downloads.contains { $0.id == task.id })
        fault.clear()
        try await library.deleteDownload(task.id, expectedGeneration: task.generation, cleanupPartial: true)
        #expect(await library.snapshot().downloads.isEmpty)
        #expect(await library.snapshot().resources[0].control.fileState == .deleted)
        try await library.shutdown()
    }

    @Test func removalRevokesQueuedRegistrationAcrossColdOpen() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await library(f, transport: transfer)
        try await owner!.configureRoot(at: f.destination); try await owner!.pauseQueue()
        let task = try await owner!.enqueueDownloads([f.entry.id], postAction: .register, startIfIdle: false)[0]
        try await owner!.unregister(task.resourceID.modelID)
        try await owner!.shutdown(); owner = nil
        let reopened = try await library(f, transport: transfer)
        try await reopened.resumeQueue(includePaused: true)
        let done = try await wait(reopened) { $0.downloads.first?.state == .completed }
        #expect(done.downloads[0].postAction == .register) // original intent remains historical fact
        #expect(done.resources[0].record.registrationState == .unregistered)
        #expect(done.resources[0].control.automaticRegistrationRevoked == true)
        let count = await transfer.requests
        try await reopened.registerResource(task.resourceID) // a new explicit action
        #expect(await reopened.snapshot().resources[0].record.registrationState == .registered)
        #expect(await transfer.requests == count)
        try await reopened.shutdown()
    }

    @Test func managerPausedRequestKeepsPolicyAfterColdOpen() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var library: ModelLibrary? = try await self.library(f, transport: transfer)
        try await library!.configureRoot(at: f.destination); try await library!.pauseQueue()
        let task = try await library!.enqueueDownloads([f.entry.id], postAction: .register, startIfIdle: false)[0]
        try await library!.cancelDownload(task.id)
        let next = try await library!.continueDownload(task.id, expectedGeneration: task.generation)
        try await library!.shutdown(); library = nil
        let reopened = try await self.library(f, transport: transfer)
        let snapshot = await reopened.snapshot()
        #expect(snapshot.queueState != .running && snapshot.downloads.last?.id == next.id)
        #expect(snapshot.downloads.last?.resourceID == next.resourceID && snapshot.downloads.last?.postAction == .register)
        #expect(await transfer.requests == 0)
        try await reopened.resumeQueue(includePaused: true)
        let complete = try await wait(reopened) { $0.downloads.last?.state == .completed }
        #expect(complete.resources[0].record.registrationState == .registered)
        try await reopened.shutdown()
    }
}


extension DownloadManagementTests {
    @Test func deletingNewerFailedHistoryCannotReviveOlderRegistrationIntentAfterColdOpen() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let server = try await LoopbackServer(f, mode: "http-403")
        var owner: ModelLibrary? = try await f.library(server: server)
        let stopped: ModelDownloadTask
        let newer: ModelDownloadTask
        do {
            let library = try #require(owner)
            try await library.configureRoot(at: f.destination)
            try await library.pauseQueue()
            let first = try await library.enqueueDownloads([f.entry.id], postAction: .register)[0]
            try await library.cancelDownload(first.id)
            stopped = try #require((await library.snapshot()).downloads.first)
            _ = try await library.enqueueDownloads([f.entry.id], postAction: .filesOnly)
            try await library.resumeQueue()
            let failed = try await wait(library) { $0.downloads.last?.state == .failed }
            newer = try #require(failed.downloads.last)
            #expect(newer.id != stopped.id && newer.postAction == .filesOnly)
            #expect(failed.resources.first?.control.downloadOwner?.matches(newer) == true)
            try await library.deleteDownload(newer.id, expectedGeneration: newer.generation)
            #expect((await library.snapshot()).resources.first?.control.downloadOwner?.taskID == newer.id)
            try await library.shutdown()
        }
        owner = nil
        let reopened = try await f.library(server: server)
        let before = await reopened.snapshot()
        #expect(before.downloads.map(\.id) == [stopped.id])
        #expect(before.resources.first?.control.downloadOwner?.taskID == newer.id)
        await #expect(throws: ModelLibraryError.self) { _ = try await reopened.continueDownload(stopped.id, expectedGeneration: stopped.generation) }
        await #expect(throws: ModelLibraryError.self) { try await reopened.deleteDownload(stopped.id, expectedGeneration: stopped.generation, cleanupPartial: true) }
        #expect((await reopened.snapshot()).downloads == before.downloads)
        try server.setMode("valid")
        let explicit = try await reopened.enqueueDownloads([f.entry.id], postAction: .filesOnly)[0]
        try await reopened.resumeQueue()
        let done = try await wait(reopened) { $0.downloads.last?.state == .completed }
        #expect(explicit.id != stopped.id && explicit.postAction == .filesOnly)
        #expect(done.resources.first?.record.registrationState == .unregistered)
        #expect(done.resources.first?.control.fileState == .verified)
        try await reopened.shutdown()
    }
}


extension DownloadManagementTests {
    @Test(arguments: ["dispatch.beforeWrite", "dispatch.afterRename"])
    func dispatchSaveFailureRetainsRecoverableQueueAndFileOwner(point: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = FixtureFault(), transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer, fault: fault)
        try await library.configureRoot(at: f.destination)
        try await library.pauseQueue()
        let initial = try await library.enqueueDownloads([f.entry.id])[0]
        let owner = try #require((await library.snapshot()).resources.first?.control.downloadOwner)
        fault.arm(point)
        try await library.resumeQueue()
        let blocked = await library.snapshot()
        #expect(blocked.queueError != nil && blocked.downloads.first?.state == .queued)
        #expect(await transfer.requests == 0)
        if point == "dispatch.beforeWrite" {
            #expect(blocked.resources.first?.control.downloadOwner == owner)
            #expect(blocked.downloads.first?.attemptID == initial.attemptID)
        } else {
            #expect(blocked.resources.first?.control.downloadOwner?.matches(try #require(blocked.downloads.first)) == true)
        }
        fault.clear()
        try await library.resumeQueue()
        let done = try await wait(library) { $0.downloads.first?.state == .completed }
        #expect(done.resources.first?.control.downloadOwner?.matches(try #require(done.downloads.first)) == true)
        #expect(done.resources.first?.control.fileState == .verified)
        try await library.shutdown()
    }
}


extension DownloadManagementTests {
    @Test(arguments: ["queued", "deleted", "noHistory", "completed", "execution"])
    func wanTokenizerUpgradePreservesExistingIdentityWithoutDownloading(state: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == "wan21-t2v-1.3b-bf16" })
        let old = ModelCatalogEntry(id: current.id, title: current.title, repository: current.repository,
            revision: current.revision, files: Array(current.files.prefix(3)), workflowProfileID: current.workflowProfileID,
            workflowIdentity: current.workflowIdentity, preparation: current.preparation)
        let transfer = FixtureTransfer([:])
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [old], transport: transfer, availableBytesOverride: UInt64.max)
        try await owner!.configureRoot(at: f.destination)
        let task = try await owner!.enqueueDownloads([old.id], postAction: .register, startIfIdle: false)[0]
        if state == "deleted" || state == "noHistory" {
            try await owner!.cancelDownload(task.id, keepPartial: true)
            if state == "deleted" { try await owner!.deleteOwnedCopy(task.resourceID) }
            else { try await owner!.clearDownloadHistory([task.id]) }
        }
        try await owner!.shutdown(); owner = nil
        let index = f.state.appendingPathComponent("index.json")
        if state == "completed" || state == "execution" {
            // Historical-state fixture only; it does not claim any model bytes were verified.
            var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
            var tasks = try #require(json["downloads"] as? [[String: Any]])
            tasks[0]["state"] = "completed"; json["downloads"] = tasks
            if state == "execution" {
                var records = try #require(json["records"] as? [[String: Any]])
                var control = try #require(records[0]["control"] as? [String: Any])
                control["role"] = "execution"; control["requiredPaths"] = ["D-VIDEO-PREPARED.json"]
                records[0]["control"] = control
                var record = try #require(records[0]["record"] as? [String: Any]); record["totalBytes"] = 42
                records[0]["record"] = record; json["records"] = records
            }
            try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: index)
        }
        let before = try Data(contentsOf: index)
        owner = try await ModelLibrary(stateDirectory: f.state, catalog: [current], transport: transfer, availableBytesOverride: UInt64.max)
        let snapshot = await owner!.snapshot(), resource = try #require(snapshot.resources.first)
        #expect(resource.id == task.resourceID)
        #expect(await transfer.requests == 0)
        #expect(try Data(contentsOf: f.state.appendingPathComponent("index.wan-tokenizer-v1.backup.json")) == before)
        if state == "deleted" {
            #expect(resource.control.fileState == .deleted)
            await #expect(throws: (any Error).self) { _ = try await owner!.continueWanTokenizerUpgrade(resource.id) }
        } else if state == "execution" {
            #expect(resource.record.totalBytes == 42 && resource.control.role == .execution)
            #expect(resource.control.requiredPaths == ["D-VIDEO-PREPARED.json"])
            await #expect(throws: (any Error).self) { _ = try await owner!.continueWanTokenizerUpgrade(resource.id) }
            await #expect(throws: (any Error).self) { _ = try await owner!.acquire(resource.record.id) }
        } else {
            #expect(resource.control.requiresTokenizerUpgrade == true && resource.control.fileState == .partial)
            #expect(resource.record.directory?.path.contains("/Staging/" + resource.record.id.description + "/Content") == true)
            let resumed = try await owner!.continueWanTokenizerUpgrade(resource.id)
            #expect(resumed.resourceID == task.resourceID && resumed.state == .queued)
            #expect(resumed.postAction == (state == "noHistory" ? .filesOnly : .register))
            #expect(await owner!.snapshot().queueState != .running)
            if state == "completed" {
                #expect(resumed.id != task.id)
                #expect(await owner!.snapshot().downloads.first { $0.id == task.id }?.state == .completed)
            }
        }
        try await owner!.shutdown(); owner = nil
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [current], transport: transfer, availableBytesOverride: UInt64.max)
        #expect(await cold.snapshot().records.first?.id == resource.record.id)
        #expect(await transfer.requests == 0)
        try await cold.shutdown()
    }
}


extension DownloadManagementTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_PITCH_MODEL_DIRECTORY"] != nil))
    func fixedPitchContentRevisionPassesActualEngineAdmissionAndPinsLease() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let source = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_PITCH_MODEL_DIRECTORY"]))
        let entry = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.pitchID })
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [entry])
        let id = try await library.registerExisting(at: source, catalogID: entry.id)
        let reference = ModelReference(directory: source, revision: PitchAnalysisRequest.modelSHA256)
        try await library.checkKnownResourceRegistration(reference)
        for revision in ["wrong", String(repeating: "0", count: 64)] {
            await #expect(throws: ModelLibraryError.self) {
                _ = try await library.acquireKnownResource(.init(directory: source, revision: revision))
            }
        }
        let base = FixtureInferenceEngine(), engine = ModelLibraryInferenceEngine(base: base, library: library)
        // Controlled executor tests wrapper admission only, not a Pitch inference result.
        let run = try await engine.submit(.init(model: reference, input: .text(.init(prompt: "fixture"))), backendID: "fixture")
        #expect(await base.submissions == 1)
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(id) }
        await run.cancel()
        #expect(await library.snapshot().records[0].activeLeaseCount == 1)
        await base.finish(.cancelled); #expect(await run.outcome() == .cancelled)
        #expect(await library.snapshot().records[0].activeLeaseCount == 0)
        try await library.unregister(id)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquireKnownResource(reference) }
        try await library.shutdown()
    }
}


extension DownloadManagementTests {
    @Test func newLeafSaveFailureRollsBackOnlyItsEmptyFileAndColdRetryWorks() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents), fault = FixtureFault()
        var owner: ModelLibrary? = try await library(f, transport: transfer, fault: fault)
        try await owner!.configureRoot(at: f.destination)
        fault.arm("download.createdLeaf")
        let task = try await owner!.enqueueDownloads([f.entry.id], postAction: .register)[0]
        _ = try await wait(owner!) { $0.downloads.first?.state == .failed }
        #expect(await transfer.requests == 0)
        let index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.state.appendingPathComponent("index.json"))) as? [String: Any])
        let rows = try #require(index["records"] as? [[String: Any]])
        #expect((rows[0]["files"] as? [String: Any])?.isEmpty == true)
        try await owner!.shutdown(); owner = nil; fault.clear()
        let cold = try await library(f, transport: transfer, fault: fault)
        let old = try #require(await cold.snapshot().downloads.first { $0.id == task.id })
        _ = try await cold.continueDownload(old.id, expectedGeneration: old.generation)
        try await cold.resumeQueue()
        let done = try await wait(cold) { $0.downloads.last?.state == .completed }
        #expect(done.records.first?.id == task.resourceID.modelID)
        #expect(done.resources.first?.control.fileState == .verified)
        try await cold.shutdown()
    }
}


extension DownloadManagementTests {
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
}

extension DownloadManagementTests {
    @Test func acquisitionSnapshotSurvivesRetryReopenAndCatalogDisplayChanges() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await library(f, transport: transfer)
        try await owner!.configureRoot(at: f.destination)
        try await owner!.pauseQueue()
        let original = try await owner!.enqueueDownloads([f.entry.id], postAction: .register)[0]
        let disclosure = try #require(original.acquisitionSnapshot)
        #expect(disclosure.catalogID == f.entry.id && disclosure.revision == f.entry.revision)
        #expect(disclosure.recipeIdentity == original.recipeIdentity && disclosure.disclosureSHA256.count == 64)
        try await owner!.cancelDownload(original.id)
        let retry = try await owner!.continuePartial(original.resourceID, resumeQueue: false)
        #expect(retry.id != original.id && retry.postAction == .register && retry.acquisitionSnapshot == disclosure)
        #expect(await owner!.snapshot().queueState == .paused)
        try await owner!.shutdown(); owner = nil
        let changed = ModelCatalogEntry(id: f.entry.id, title: "Changed display title", repository: f.entry.repository,
            revision: f.entry.revision, files: f.entry.files, imageProfile: f.entry.imageProfile, modelSpec: "Changed display specification", acquisitionDisclosure: try ModelCatalog.entries().first!.acquisitionDisclosure)
        let reopened = try await library(f, transport: transfer, catalog: [changed])
        let snapshot = await reopened.snapshot()
        #expect(changed.acquisitionDisclosure != disclosure.disclosure)
        #expect(snapshot.downloads.first { $0.id == retry.id }?.acquisitionSnapshot == disclosure)
        #expect(snapshot.queueState == .waitingForResume && snapshot.downloads.count == 2)
        #expect(await transfer.requests == 0)
        var legacyJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(retry)) as? [String: Any])
        legacyJSON.removeValue(forKey: "acquisitionSnapshot")
        let legacy = try JSONDecoder().decode(ModelDownloadTask.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        #expect(legacy.acquisitionSnapshot == nil && legacy.postAction == retry.postAction && legacy.id == retry.id)
        try await reopened.shutdown()
    }

    @Test(arguments: [false, true])
    func aceDataInventoryMigratesBothQueuedRecipesWithoutNetwork(olderURLs: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == LegacyDecoderInventory.catalogID })
        let legacy = LegacyDecoderInventory.legacyInstallation(current)
        let old = olderURLs ? ModelLibrary.legacyACESourceEntry(legacy) : legacy
        let transport = FixtureTransfer([:])
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [old],
            transport: transport, availableBytesOverride: UInt64.max / 2)
        try await owner!.configureRoot(at: f.destination)
        try await owner!.pauseQueue()
        let request = try await owner!.enqueueDownloads([old.id])[0]
        #expect(request.recipeIdentity == (olderURLs
            ? "a46868390457c8b498fb55f1a0ae3a5f312d59315ab4a970e6aa90b251288460"
            : "d31c393e1b88a29c2b634bcb962da80b938aabe50e8bdd338499f71c1b87360e"))
        try await owner!.shutdown(); owner = nil
        let original = try Data(contentsOf: f.state.appendingPathComponent("index.json"))
        let priorBackup = f.state.appendingPathComponent("index.ace-source-v1.backup.json")
        try Data("prior".utf8).write(to: priorBackup)
        for _ in 0..<2 {
            let library = try await ModelLibrary(stateDirectory: f.state, catalog: [current], transport: transport,
                availableBytesOverride: UInt64.max / 2)
            let snapshot = await library.snapshot()
            let task = try #require(snapshot.downloads.first)
            #expect(task.id == request.id && task.resourceID == request.resourceID)
            let currentIdentity = try ModelLibrary.recipeIdentity(current)
            #expect(task.recipeIdentity == currentIdentity)
            #expect(task.acquisitionSnapshot == request.acquisitionSnapshot)
            #expect(snapshot.records.first?.totalBytes == current.totalBytes)
            #expect(snapshot.queueState == .waitingForResume && task.state == .paused)
            #expect(try Data(contentsOf: priorBackup) == Data("prior".utf8))
            #expect(try Data(contentsOf: f.state.appendingPathComponent("index.ace-data-v1.backup.json")) == original)
            try await library.shutdown()
        }
        #expect(await transport.requests == 0)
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

    @Test func aceSourceCorrectionKeepsExactFilesTaskAndSnapshot() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        let old = ModelLibrary.legacyACESourceEntry(current), transport = FixtureTransfer([:])
        #expect(zip(old.files, current.files).allSatisfy { $0.path == $1.path && $0.size == $1.size && $0.sha256 == $1.sha256 })
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [old], transport: transport, availableBytesOverride: UInt64.max / 2)
        try await owner!.configureRoot(at: f.destination); try await owner!.pauseQueue()
        let original = try await owner!.enqueueDownloads([old.id], postAction: .filesOnly)[0]
        try await owner!.shutdown(); owner = nil
        let reopened = try await ModelLibrary(stateDirectory: f.state, catalog: [current], transport: transport, availableBytesOverride: UInt64.max / 2)
        let snapshot = await reopened.snapshot(), task = try #require(snapshot.downloads.first)
        #expect(task.id == original.id && task.resourceID == original.resourceID && task.postAction == original.postAction)
        #expect(task.recipeIdentity != original.recipeIdentity && task.generation != original.generation)
        #expect(task.acquisitionSnapshot == original.acquisitionSnapshot && snapshot.queueState == .waitingForResume)
        #expect(FileManager.default.fileExists(atPath: f.state.appendingPathComponent("index.ace-source-v1.backup.json").path))
        #expect(await transport.requests == 0)
        try await reopened.shutdown()
    }
    @Test(arguments: ["backup", "state.beforeWrite", "state.afterRename"], [false, true])
    func aceSourceCorrectionFailureKeepsRecoverableIndex(point: String, dataInventory: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        let old = dataInventory ? LegacyDecoderInventory.legacyInstallation(current).testInventory() : ModelLibrary.legacyACESourceEntry(current)
        let backup = dataInventory ? "index.ace-data-v1.backup.json" : "index.ace-source-v1.backup.json"
        let backupPoint = dataInventory ? "aceDataInventory.backup" : "aceSourceCorrection.backup"
        let transport = FixtureTransfer([:])
        var first: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [old], transport: transport, availableBytesOverride: UInt64.max / 2)
        try await first!.configureRoot(at: f.destination); try await first!.pauseQueue()
        let task = try await first!.enqueueDownloads([old.id], postAction: .register)[0]
        try await first!.cancelDownload(task.id) // terminal history must retain its frozen recipe
        try await first!.shutdown(); first = nil
        let index = f.state.appendingPathComponent("index.json"), bytes = try Data(contentsOf: f.state.appendingPathComponent("index.json"))
        let fault = FixtureFault(); fault.arm(point == "backup" ? backupPoint : point)
        await #expect(throws: (any Error).self) {
            try await ModelLibrary(stateDirectory: f.state, catalog: [current], transport: transport,
                availableBytesOverride: UInt64.max / 2, checkpoint: { try fault.check($0) })
        }
        if point != "state.afterRename" { #expect(try Data(contentsOf: index) == bytes) }
        if point != "backup" { #expect(try Data(contentsOf: f.state.appendingPathComponent(backup)) == bytes) }
        fault.clear()
        for _ in 0..<2 {
            let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [current], transport: transport, availableBytesOverride: UInt64.max / 2)
            let snapshot = await cold.snapshot()
            #expect(snapshot.resources.count == 1 && snapshot.downloads.count == 1)
            #expect(snapshot.downloads[0].id == task.id && snapshot.downloads[0].recipeIdentity == task.recipeIdentity)
            #expect(snapshot.downloads[0].postAction == .register && snapshot.downloads[0].state == .cancelled)
            try await cold.shutdown()
        }
        #expect(await transport.requests == 0)
    }

}

extension DownloadManagementTests {
    private func preparedDownloadEntry(_ f: LibraryFixture, ltx: Bool = false) -> ModelCatalogEntry {
        .init(id: ltx ? "ltx-2.5-bf16" : "minimax-h3-fl2va-bf16", title: "Prepared fixture",
            repository: "fixture/prepared", revision: ltx ? "e378b7e1b50fcb1795fce74219b40bb0b1ede1e2" : "42ed227ee7df40d41602854ae760620d6eb651fe",
            files: f.entry.files, workflowProfileID: ltx ? "d.video.ltx-2.5-dev-bf16-full-v1" : "d.video.minimax-h3-fl2va-bf16-full-v1",
            preparation: .required).testInventory()
    }
    private func preparedRevision(_ entry: ModelCatalogEntry) throws -> String {
        try #require(ModelVideoPreparation.profile(for: entry)) + "@" + entry.revision
    }
    private func waitForValidator(_ gate: DownloadPreparationGate) async throws {
        for _ in 0..<500 {
            if await gate.entered { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Preparation validator did not enter")
        throw ModelLibraryError.storage("Fixture validator timed out")
    }

    @Test(arguments: [false, true])
    func confirmedDownloadPreparesExactChildBeforeNextDownload(ltx: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f, ltx: ltx), ready = entry(f, id: "next"), gate = DownloadPreparationGate()
        let revision = try preparedRevision(raw), transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer, catalog: [raw, ready])
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { url in await gate.enter(); return .init(directory: url, revision: revision) }
        let tasks = try await library.enqueueDownloads([raw.id, ready.id], postAction: .register, prepareAfterDownload: true)
        let held = try await wait(library) { $0.resources.contains { $0.control.role == .execution } && $0.downloads[0].preparationRunning == true }
        #expect(held.downloads[0].state == .completed)
        #expect(held.downloads[0].hasPreparationConsent)
        #expect(held.downloads[1].attempts == 0)
        #expect(await transfer.requests == raw.files.count)
        #expect(held.records.first { $0.id == tasks[0].resourceID.modelID }?.activeLeaseCount ?? 0 > 0)
        await #expect(throws: ModelLibraryError.self) { try await library.clearDownloadHistory([tasks[0].id]) }
        await #expect(throws: ModelLibraryError.self) { try await library.unregister(tasks[0].resourceID.modelID) }
        await gate.open()
        let done = try await wait(library) { $0.downloads[0].preparedResourceID != nil && $0.downloads[1].state == .completed }
        let child = try #require(done.resources.first { $0.id == done.downloads[0].preparedResourceID })
        #expect(child.control.parentResourceID == tasks[0].resourceID)
        #expect(child.record.registrationState == .registered)
        #expect(child.record.storage == .managed)
        #expect(done.resources.filter { $0.record.catalogID == raw.id }.count == 2)
        #expect(try await library.resolve(child.record.id).revision == revision)
        let original = try #require(done.records.first { $0.id == tasks[0].resourceID.modelID }?.directory)
        #expect(try ModelDirectory(original).verify(raw.files).count == raw.files.count)
        let profile = try #require(ModelVideoPreparation.profile(for: raw))
        let marker = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "profile": profile, "modelRevision": raw.revision], options: [.sortedKeys])
        #expect(raw.additionalPreparationBytes == raw.totalBytes + UInt64(marker.count))
        #expect(await transfer.requests == raw.files.count + ready.files.count)
        try await library.shutdown()
    }

    @Test func preparationRegistrationFailureColdRetryReusesChildWithNoDownloadOrSpace() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), revision = try preparedRevision(raw), transfer = FixtureTransfer(f.contents)
        var owner: ModelLibrary? = try await self.library(f, transport: transfer, catalog: [raw])
        try await owner!.configureRoot(at: f.destination)
        await owner!.configureDownloadPreparation { _ in throw DIssue("Fixture validation failure", code: "model.failure.preparedValidationUnavailable") }
        _ = try await owner!.enqueueDownloads([raw.id], postAction: .register, prepareAfterDownload: true)
        let failed = try await wait(owner!) { $0.downloads.first?.postActionError != nil }
        let task = try #require(failed.downloads.first), child = try #require(failed.resources.first { $0.control.role == .execution })
        #expect(task.state == .completed && task.hasPreparationConsent)
        #expect(task.postActionErrorCode == "model.failure.preparedValidationUnavailable")
        let childURL = try #require(child.record.directory)
        let directory = try ModelDirectory(childURL), identity = directory.identity
        let requiredPaths = try #require(child.control.requiredPaths)
        let bytes = try directory.entries(expectedPaths: Set(requiredPaths))
        let count = await transfer.requests
        try await owner!.shutdown(); owner = nil
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], transport: transfer, availableBytesOverride: 0)
        await cold.configureDownloadPreparation { url in .init(directory: url, revision: revision) }
        #expect(await cold.snapshot().downloads[0].postActionError != nil)
        try await cold.retryDownloadRegistration(task.id, expectedGeneration: task.generation, expected: .init(task))
        let recovered = try await wait(cold) { $0.downloads[0].preparedResourceID == child.id && $0.downloads[0].preparationRunning != true }
        #expect(recovered.downloads[0].postActionError == nil)
        #expect(recovered.downloads[0].generation != task.generation)
        await #expect(throws: ModelLibraryError.self) {
            try await cold.retryDownloadRegistration(task.id, expectedGeneration: task.generation, expected: .init(task))
        }
        #expect(await cold.snapshot().downloads == recovered.downloads)
        #expect(recovered.resources.count == 2)
        let recoveredURL = try #require(recovered.records.first { $0.id == child.record.id }?.directory)
        #expect(try ModelDirectory(recoveredURL).identity.sameNode(identity))
        #expect(try directory.entries(expectedPaths: Set(bytes.keys)) == bytes)
        #expect(await transfer.requests == count)
        try await cold.shutdown()
    }

    @Test(arguments: [ModelDownloadPostAction.filesOnly, .register])
    func oldDownloadIntentIsNotUpgradedByNewAcquisition(intent: ModelDownloadPostAction) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), transfer = FixtureTransfer(f.contents, gated: true), called = Mutex(0)
        let library = try await self.library(f, transport: transfer, catalog: [raw])
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { url in called.withLock { $0 += 1 }; return .init(directory: url, revision: "unused") }
        let old = try await library.enqueueDownloads([raw.id], postAction: intent)[0]
        _ = try await wait(library) { $0.downloads[0].attempts == 1 }
        let current = try await library.enqueueDownloads([raw.id], postAction: .register, prepareAfterDownload: true)[0]
        #expect(current.id == old.id && current.postAction == intent && current.preparationConsent == nil)
        await transfer.openGate()
        let done = try await wait(library) { $0.downloads[0].state == .completed }
        #expect(done.resources.count == 1)
        #expect(done.records[0].state == .preparationRequired)
        #expect(called.withLock { $0 } == 0)
        let encoded = try JSONEncoder().encode(done.downloads[0])
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["preparationConsent", "preparationRunning", "preparedResourceID"] { legacy.removeValue(forKey: key) }
        let decoded = try JSONDecoder().decode(ModelDownloadTask.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.postAction == intent && !decoded.hasPreparationConsent)
        try await library.shutdown()
    }

    @Test func cancelledPreparationDrainsAndRetainsCompletedFilesAndIntent() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), ready = entry(f, id: "next"), revision = try preparedRevision(raw)
        let transfer = FixtureTransfer(f.contents), gate = DownloadPreparationGate(), returned = Mutex(false)
        let library = try await self.library(f, transport: transfer, catalog: [raw, ready])
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { url in await gate.enter(); return .init(directory: url, revision: revision) }
        let tasks = try await library.enqueueDownloads([raw.id, ready.id], postAction: .register, prepareAfterDownload: true)
        _ = try await wait(library) { $0.downloads[0].preparationRunning == true && $0.resources.contains { $0.control.role == .execution } }
        try await waitForValidator(gate)
        let cancel = Task { try await library.cancelDownload(tasks[0].id); returned.withLock { $0 = true } }
        try await Task.sleep(for: .milliseconds(30))
        #expect(!returned.withLock { $0 })
        #expect(await library.snapshot().downloads[1].attempts == 0)
        await gate.open(); try await cancel.value
        let stopped = try await wait(library) { $0.downloads[1].state == .completed }
        #expect(stopped.downloads[0].state == .completed && stopped.downloads[0].hasPreparationConsent)
        #expect(stopped.downloads[0].preparedResourceID == nil && stopped.downloads[0].postActionError != nil)
        #expect(stopped.records.first { $0.id == tasks[0].resourceID.modelID }?.downloadedBytes == raw.totalBytes)
        #expect(stopped.records.allSatisfy { $0.activeLeaseCount == 0 })
        try await library.shutdown()
    }

    @Test(arguments: [false, true])
    func revokedPreparedChildCannotBeRestoredByDownloadRetry(delete: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), revision = try preparedRevision(raw), transfer = FixtureTransfer(f.contents)
        let library = try await self.library(f, transport: transfer, catalog: [raw])
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { _ in throw DIssue("Fixture failure", code: "model.failure.preparedValidationUnavailable") }
        _ = try await library.enqueueDownloads([raw.id], postAction: .register, prepareAfterDownload: true)
        let failed = try await wait(library) { $0.downloads[0].postActionError != nil }
        let child = try #require(failed.resources.first { $0.control.role == .execution }), task = failed.downloads[0]
        if delete { try await library.deleteOwnedCopy(child.id) }
        else { try await library.unregister(child.record.id) }
        let calls = Mutex(0)
        await library.configureDownloadPreparation { url in calls.withLock { $0 += 1 }; return .init(directory: url, revision: revision) }
        try await library.retryDownloadRegistration(task.id, expectedGeneration: task.generation)
        let rejected = try await wait(library) { $0.downloads[0].postActionErrorCode == "model.failure.preparedAdditionRevoked" }
        #expect(calls.withLock { $0 } == 0)
        if delete { #expect(rejected.resources.first { $0.id == child.id }?.control.fileState == .deleted) }
        else { #expect(rejected.resources.first { $0.id == child.id }?.record.registrationState == .unregistered) }
        #expect(rejected.downloads[0].state == .completed)
        #expect(rejected.resources.count == 2)
        try await library.shutdown()
    }

    @Test func revokingQueuedSourceDoesNotRestartPreparationAfterDownload() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), transfer = FixtureTransfer(f.contents), calls = Mutex(0)
        let library = try await self.library(f, transport: transfer, catalog: [raw])
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { url in calls.withLock { $0 += 1 }; return .init(directory: url, revision: "unused") }
        let task = try await library.enqueueDownloads([raw.id], postAction: .register, startIfIdle: false, prepareAfterDownload: true)[0]
        try await library.unregister(task.resourceID.modelID)
        try await library.resumeQueue()
        let done = try await wait(library) { $0.downloads[0].postActionError != nil }
        #expect(done.downloads[0].state == .completed)
        #expect(done.resources.count == 1 && done.resources[0].control.fileState == .verified)
        #expect(done.resources[0].control.automaticRegistrationRevoked == true)
        #expect(calls.withLock { $0 } == 0)
        try await library.shutdown()
    }

    @Test func explicitPreparationBudgetIsCheckedBeforeDownloading() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), transfer = FixtureTransfer(f.contents)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], transport: transfer,
            availableBytesOverride: raw.totalBytes + 64 * 1024 * 1024)
        try await library.configureRoot(at: f.destination)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await library.enqueueDownloads([raw.id], postAction: .register, prepareAfterDownload: true)
        }
        #expect(await library.snapshot().downloads.isEmpty)
        #expect(await library.snapshot().resources.isEmpty)
        #expect(await transfer.requests == 0)
        try await library.shutdown()
    }

    @Test(arguments: ["retryPreparation.beforeWrite", "retryPreparation.afterRename", "prepareDownload.beforeWrite"])
    func r5RetryOwnershipTracksDurableTransition(at point: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), revision = try preparedRevision(raw)
        let transfer = FixtureTransfer(f.contents), fault = FixtureFault(), calls = Mutex(0)
        let library = try await self.library(f, transport: transfer, catalog: [raw], fault: fault)
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { url in calls.withLock { $0 += 1 }; return .init(directory: url, revision: revision) }
        fault.arm("preparationReceipt.beforeWrite")
        _ = try await library.enqueueDownloads([raw.id], postAction: .register, prepareAfterDownload: true)
        let failed = try await wait(library) { $0.downloads[0].postActionError != nil && $0.downloads[0].preparedResourceID != nil }
        let task = failed.downloads[0], count = await transfer.requests
        let recorded = Mutex([UUID]())
        fault.arm(point)
        await #expect(throws: (any Error).self) {
            try await library.retryDownloadRegistration(task.id, expectedGeneration: task.generation,
                                                         expected: .init(task)) { next in
                recorded.withLock { $0.append(next.generation) }
            }
        }
        let current = await library.snapshot().downloads[0]
        if point == "retryPreparation.beforeWrite" {
            #expect(current.generation == task.generation && recorded.withLock { $0.isEmpty })
        } else {
            #expect(current.generation != task.generation)
            #expect(recorded.withLock { $0 } == [current.generation])
        }
        fault.clear()
        if current.postActionError != nil {
            try await library.retryDownloadRegistration(current.id, expectedGeneration: current.generation, expected: .init(current))
        } else {
            try await library.resumeQueue()
        }
        let done = try await wait(library) { $0.downloads[0].postActionError == nil && $0.downloads[0].preparationRunning != true }
        #expect(done.downloads[0].preparedResourceID == task.preparedResourceID)
        #expect(await transfer.requests == count)
        #expect(calls.withLock { $0 } == 1)
        try await library.shutdown()
    }

    @Test func preparationReceiptSaveRetryDoesNotPrepareOrDownloadAgain() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), revision = try preparedRevision(raw)
        let transfer = FixtureTransfer(f.contents), fault = FixtureFault(), calls = Mutex(0)
        let library = try await self.library(f, transport: transfer, catalog: [raw], fault: fault)
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { url in calls.withLock { $0 += 1 }; return .init(directory: url, revision: revision) }
        fault.arm("preparationReceipt.beforeWrite")
        _ = try await library.enqueueDownloads([raw.id], postAction: .register, prepareAfterDownload: true)
        let failed = try await wait(library) { $0.downloads[0].postActionError != nil && $0.downloads[0].preparedResourceID != nil }
        let task = failed.downloads[0], child = try #require(failed.resources.first { $0.id == task.preparedResourceID })
        #expect(child.record.registrationState == .registered)
        let childURL = try #require(child.record.directory)
        let identity = try ModelDirectory(childURL).identity, count = await transfer.requests
        fault.clear()
        try await library.retryDownloadRegistration(task.id, expectedGeneration: task.generation)
        let done = try await wait(library) { $0.downloads[0].postActionError == nil && $0.downloads[0].preparationRunning != true }
        #expect(done.downloads[0].preparedResourceID == child.id)
        let doneURL = try #require(done.records.first { $0.id == child.record.id }?.directory)
        #expect(try ModelDirectory(doneURL).identity.sameNode(identity))
        #expect(await transfer.requests == count)
        #expect(done.resources.count == 2)
        #expect(calls.withLock { $0 } == 1)
        try await library.shutdown()
    }

    @Test func shutdownDrainsPreparationBeforeClosingAndDoesNotDispatchNextDownload() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = preparedDownloadEntry(f), ready = entry(f, id: "next"), revision = try preparedRevision(raw)
        let transfer = FixtureTransfer(f.contents), gate = DownloadPreparationGate(), returned = Mutex(false)
        let library = try await self.library(f, transport: transfer, catalog: [raw, ready])
        try await library.configureRoot(at: f.destination)
        await library.configureDownloadPreparation { url in await gate.enter(); return .init(directory: url, revision: revision) }
        _ = try await library.enqueueDownloads([raw.id, ready.id], postAction: .register, prepareAfterDownload: true)
        try await waitForValidator(gate)
        let closing = Task { try await library.shutdown(); returned.withLock { $0 = true } }
        try await Task.sleep(for: .milliseconds(30))
        #expect(!returned.withLock { $0 })
        #expect(await library.snapshot().downloads[1].attempts == 0)
        await gate.open(); try await closing.value
        let stopped = await library.snapshot()
        #expect(stopped.downloads[0].state == .completed && stopped.downloads[0].hasPreparationConsent)
        #expect(stopped.downloads[0].preparationRunning == false)
        #expect(stopped.downloads[1].attempts == 0)
        #expect(stopped.records.allSatisfy { $0.activeLeaseCount == 0 })
        #expect(await transfer.requests == raw.files.count)
    }
}

/// Intentionally ignores cancellation until released, proving the owner drains
/// a late validator instead of dispatching another heavy operation early.
private actor DownloadPreparationGate {
    private var opened = false
    private(set) var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func enter() async { entered = true; if !opened { await withCheckedContinuation { waiters.append($0) } } }
    func open() { opened = true; let pending = waiters; waiters = []; for waiter in pending { waiter.resume() } }
}
