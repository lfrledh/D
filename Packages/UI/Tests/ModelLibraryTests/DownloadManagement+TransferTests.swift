import DTestSupport
import CryptoKit
import Darwin
import DInference
import Foundation
import Synchronization
import Testing
@testable import DWorkbench

extension DownloadManagementTests {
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
            await #expect(throws: (any Error).self) { _ = try await owner!.continueTokenizerUpgrade(resource.id) }
        } else if state == "execution" {
            #expect(resource.record.totalBytes == 42 && resource.control.role == .execution)
            #expect(resource.control.requiredPaths == ["D-VIDEO-PREPARED.json"])
            await #expect(throws: (any Error).self) { _ = try await owner!.continueTokenizerUpgrade(resource.id) }
            await #expect(throws: (any Error).self) { _ = try await owner!.acquire(resource.record.id) }
        } else {
            #expect(resource.control.requiresTokenizerUpgrade == true && resource.control.fileState == .partial)
            #expect(resource.record.directory?.path.contains("/Staging/" + resource.record.id.description + "/Content") == true)
            let resumed = try await owner!.continueTokenizerUpgrade(resource.id)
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

    @Test(arguments: ["backup", "state.beforeWrite", "state.afterRename"], [false, true])
    func aceSourceCorrectionFailureKeepsRecoverableIndex(point: String, dataInventory: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        let old = dataInventory ? LegacyDecoderInventory.legacyInstallation(current).testInventory() : ModelLibrary.legacySourceEntry(current)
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
        try await gate.waitForCancellation()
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
        try await gate.waitForCancellation()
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
