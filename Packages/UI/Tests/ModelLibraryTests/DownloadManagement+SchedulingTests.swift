import DTestSupport
import CryptoKit
import Darwin
import DInference
import Foundation
import Synchronization
import Testing
@testable import DWorkbench

extension DownloadManagementTests {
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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_PITCH_MODEL_DIRECTORY"] != nil))
    func fixedPitchContentRevisionPassesActualEngineAdmissionAndPinsLease() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let source = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_PITCH_MODEL_DIRECTORY"]))
        let entry = try #require(ModelCatalog.entries().first { $0.id == "swift-f0-0.1.2-cpu-v1" })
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

    @Test(arguments: [false, true])
    func aceDataInventoryMigratesBothQueuedRecipesWithoutNetwork(olderURLs: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == LegacyDecoderInventory.catalogID })
        let legacy = LegacyDecoderInventory.legacyInstallation(current)
        let old = olderURLs ? ModelLibrary.legacySourceEntry(legacy) : legacy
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
}
