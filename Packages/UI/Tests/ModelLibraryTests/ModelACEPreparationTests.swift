import DTestSupport
import CryptoKit
import Darwin
import DInference
import Foundation
import Testing
import Synchronization
@testable import DWorkbench

@Suite(.serialized) struct ModelACEPreparationTests {
    @Test func aceDecoderProvenanceAcceptsOnlyCompletePinnedHistoricalCode() throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let entry = ModelCatalogEntry(id: LegacyDecoderInventory.catalogID, title: f.entry.title,
            repository: "ACE-Step/acestep-v15-xl-sft", revision: f.entry.revision, files: f.entry.files,
            workflowProfileID: f.entry.workflowProfileID, workflowIdentity: f.entry.workflowIdentity).testInventory()
        let derived = f.source.appendingPathComponent("D-ACE-F32-v1")
        try f.prepare(f.source, derived)
        let root = try ModelDirectory(f.source)
        let path = derived.appendingPathComponent("manifest.json")
        var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var source = try #require(manifest["source"] as? [String: Any])
        let data = try #require(source["files"] as? [[String: Any]])
        let code: [[String: Any]] = LegacyDecoderInventory.legacyCode.map {
            ["path": $0.path, "size": $0.size, "sha256": $0.sha256, "role": "xl"]
        }
        func write(_ rows: [[String: Any]]) throws {
            source["files"] = rows
            manifest["source"] = source
            try JSONSerialization.data(withJSONObject: manifest).write(to: path)
        }
        for rows in [data, data + code] {
            try write(rows)
            let before = try Data(contentsOf: path)
            let required = try ModelAttachment(entry).requiredFiles(in: root)
            #expect(required.count == entry.files.count + 34)
            #expect(required.allSatisfy { !$0.path.hasSuffix(".py") })
            #expect(try Data(contentsOf: path) == before)
        }
        var changed = code
        changed[0]["sha256"] = String(repeating: "0", count: 64)
        for rows in [data + changed, data + Array(code.dropLast()), Array(data.dropLast()) + code] {
            try write(rows)
            #expect(throws: ModelLibraryError.self) {
                try ModelAttachment(entry).requiredFiles(in: root)
            }
        }
    }

    // A queue held for later still reserves its writes when the user decides
    // whether to prepare an original. The two confirmations must agree.
    @Test func r5PreparationQuoteIncludesQueueBesideOriginalAndDerivedWrites() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let download = try LibraryFixture(); defer { download.clean() }
        let derived = try ModelAttachment(f.entry).estimatedDerivedBytes(in: ModelDirectory(f.source))
        let available = f.entry.totalBytes + derived + 64 * 1024 * 1024
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, download.entry],
            availableBytesOverride: available, conversions: .fixture(f.entry, residency: .low, action: { _, source, target in try f.prepare(source, target) }))
        try await library.configureRoot(at: f.destination)
        try await library.pauseQueue()
        _ = try await library.enqueueDownloads([download.entry.id], startIfIdle: false)
        let choice = try await library.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
        let copy = try #require(await library.localFileSpace(choice))
        let preparation = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(preparation.additionalBytes == f.entry.totalBytes + derived)
        #expect(preparation.requiredFreeBytes == available + download.entry.totalBytes)
        #expect(copy.requiredFreeBytes == preparation.requiredFreeBytes)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.prepareModelFiles(preparation) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.installations.path).isEmpty)
        try await library.shutdown()
    }

    @Test func originalReadAndProposalDoNotCreateWeights() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await f.library(); try await library.configureRoot(at: f.destination)
        let before = try ModelDirectory(f.source).requiredTree(paths: Set(f.entry.files.map(\.path)))
        let selection = try await library.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
        #expect(selection.supportsOriginal)
        _ = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(!proposal.alreadyAuthorized && proposal.additionalBytes > f.entry.totalBytes)
        #expect(try ModelDirectory(f.source).requiredTree(paths: Set(f.entry.files.map(\.path))) == before)
        #expect(!FileManager.default.fileExists(atPath: f.source.appendingPathComponent("D-ACE-F32-v1").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Installations").path).isEmpty)
        try await library.shutdown()
    }
    @Test func refreshingSourceAlsoDetectsMissingAndReturningExecutionCopy() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await f.library()
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let lease = try await library.prepareModelFiles(proposal)
        let copy = lease.reference, copyID = lease.modelID
        await library.release(lease)
        let snapshot = await library.snapshot()
        let source = try #require(snapshot.resources.first { $0.control.executionCopyID == copyID })
        let parked = copy.directory.deletingLastPathComponent().appendingPathComponent("offline-copy")
        try FileManager.default.moveItem(at: copy.directory, to: parked)
        let absent = await library.checkAvailability(ids: [source.record.id])
        #expect(absent.records.first { $0.id == copyID }?.availability != .available)
        try FileManager.default.moveItem(at: parked, to: copy.directory)
        let remounted = await library.checkAvailability(ids: [source.record.id])
        #expect(remounted.records.first { $0.id == copyID }?.availability == .available)
        let reopenedCopy = try #require(await library.acquireKnownResource(f.request.model))
        #expect(reopenedCopy.modelID == copyID)
        await library.release(reopenedCopy)
        try await library.shutdown()
    }

    @Test func completeCopySurvivesSourceRemovalAndColdOpen() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        var library: ModelLibrary? = try await f.library(); try await library!.configureRoot(at: f.destination)
        let proposal = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        let lease = try await library!.prepareModelFiles(proposal)
        let copy = lease.reference, copyID = lease.modelID
        #expect(copy.directory != f.source)
        let root = try ModelDirectory(copy.directory)
        let files = try ModelAttachment(f.entry).requiredFiles(in: root)
        #expect(files.count == f.entry.files.count + 34)
        _ = try root.verifyRequired(files)
        await #expect(throws: ModelLibraryError.self) { try await library!.deleteOwnedCopy(.init(rawValue: copyID.rawValue)) }
        await library!.release(lease)
        try FileManager.default.moveItem(at: f.source, to: f.root.appendingPathComponent("source-isolated"))
        let redirected = try #require(await library!.acquireKnownResource(f.request.model))
        #expect(redirected.reference == copy)
        await library!.release(redirected)
        try await library!.shutdown(); library = nil
        library = try await f.library()
        #expect(try await library!.resolve(copyID) == copy)
        let request = InferenceRequest(model: copy, input: f.request.input)
        #expect(try await library!.modelFilePreparation(for: request, entryToken: UUID()) == nil)
        try await library!.shutdown()
    }
    @Test func lowSpaceStopsBeforeCopyAndPreparedOriginalRemainsAllowed() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await f.library(available: 1); try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        await #expect(throws: ModelLibraryError.self) { _ = try await library.prepareModelFiles(proposal) }
        try f.prepare(f.source, f.source.appendingPathComponent("D-ACE-F32-v1"))
        #expect(try await library.modelFilePreparation(for: f.request, entryToken: UUID()) == nil)
        let selection = try await library.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
        #expect(selection.supportsOriginal)
        let id = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        let reference = try await library.resolve(id)
        #expect(reference.directory.path == f.source.path)
        try await library.shutdown()
    }
    @Test func preparedCleanupRequiresCompleteSourceAndNoLeaseThenReusesInstallation() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await f.library(); try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let lease = try await library.prepareModelFiles(proposal)
        let prepared = try #require(await library.snapshot().resources.first { $0.record.id == lease.modelID })
        #expect(prepared.showsAttachmentCleanup(for: f.entry))
        #expect(prepared.showsAttachmentCleanup(for: nil))
        var unknown = prepared.control
        unknown.preparationRecipe = "complete-package"
        let unrelated = ModelResource(record: prepared.record, control: unknown)
        #expect(!unrelated.showsAttachmentCleanup(for: f.entry))
        #expect(!unrelated.showsAttachmentCleanup(for: nil))
        await #expect(throws: ModelLibraryError.self) { try await library.clearRebuildableModelFiles(.init(rawValue: lease.modelID.rawValue)) }
        await library.release(lease)
        try await library.clearRebuildableModelFiles(.init(rawValue: lease.modelID.rawValue))
        let cleared = try #require(await library.snapshot().resources.first { $0.record.id == lease.modelID })
        #expect(!cleared.showsAttachmentCleanup(for: f.entry))
        #expect(!FileManager.default.fileExists(atPath: lease.reference.directory.appendingPathComponent("D-ACE-F32-v1").path))
        _ = try ModelDirectory(lease.reference.directory).verifyRequired(f.entry.files)
        let request = InferenceRequest(model: lease.reference, input: f.request.input)
        let rebuild = try #require(await library.modelFilePreparation(for: request, entryToken: UUID()))
        #expect(rebuild.alreadyAuthorized && rebuild.additionalBytes < rebuild.retainedBytes)
        let next = try await library.prepareModelFiles(rebuild)
        #expect(next.modelID == lease.modelID)
        await library.release(next)
        try await library.shutdown()
    }
    @Test @MainActor func automaticLowMemoryNeverGrantsCopyConsentAndCancelIsInert() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await f.library(); try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let suite = "D.ModelCopyConsent." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite)); defer { settings.removePersistentDomain(forName: suite) }
        let owner = LowMemoryDecisionStore(settings: settings); owner.setPreference(.allow)
        let pending = Task { try await owner.decideFileCopy(proposal) }
        for _ in 0..<100 where owner.pendingFiles == nil { await Task.yield() }
        #expect(owner.pendingFiles != nil)
        #expect(!owner.resolveFiles(proposalID: proposal.id, entryToken: UUID(), copy: true))
        #expect(owner.resolveFiles(proposalID: proposal.id, entryToken: proposal.entryToken, copy: false))
        #expect(try await pending.value == nil)
        #expect(await library.snapshot().resources.isEmpty)
        let confirmed = Task { try await owner.decideFileCopy(proposal) }
        for _ in 0..<100 where owner.pendingFiles == nil { await Task.yield() }
        #expect(owner.resolveFiles(proposalID: proposal.id, entryToken: proposal.entryToken, copy: true))
        #expect(!owner.resolveFiles(proposalID: proposal.id, entryToken: proposal.entryToken, copy: true))
        #expect(try await confirmed.value?.id == proposal.id)
        #expect(owner.preference == .allow)
        try await library.shutdown()
    }

    @Test func preparedIndexFailureRetainsCompleteFilesAndRetriesOnlyPublication() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let fail = Mutex(true)
        let library = try await f.library { point in
            if point == "prepared.beforeWrite", fail.withLock({ value in let was = value; value = false; return was }) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        await #expect(throws: (any Error).self) { _ = try await library.prepareModelFiles(proposal) }
        let first = try #require(await library.snapshot().resources.first { $0.record.storage == .managed })
        let root = try ModelDirectory(try #require(first.record.directory))
        let stage = try f.pendingContent()
        let before = try stage.entries()
        #expect(!FileManager.default.fileExists(atPath: root.url.appendingPathComponent("D-ACE-F32-v1").path))
        let next = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(next.additionalBytes == 0 && next.alreadyAuthorized)
        let lease = try await library.prepareModelFiles(next)
        #expect(lease.modelID == first.record.id)
        let published = try root.child("D-ACE-F32-v1")
        #expect(published.identity.sameNode(stage.identity))
        #expect(try published.entries() == before)
        await library.release(lease); try await library.shutdown()
    }

    @Test func firstDestinationAllowsOnlyTheConfirmedSourceLease() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, other.entry],
            conversions: .fixture(f.entry, residency: .low, action: { try f.prepare($1, $2) }))
        let sourceID = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        let sourceLease = try await library.acquire(sourceID)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(proposal.destination == nil)
        let otherID = try await library.registerExisting(at: other.source, catalogID: other.entry.id)
        let otherLease = try await library.acquire(otherID)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.configureFilePreparationLocation(f.destination, proposal: proposal) }
        #expect(await library.snapshot().rootURL == nil)
        await library.release(otherLease)
        let configured = try await library.configureFilePreparationLocation(f.destination, proposal: proposal)
        #expect(configured.id == proposal.id && configured.entryToken == proposal.entryToken)
        // Ordinary migration is still disallowed while any model is pinned.
        await #expect(throws: ModelLibraryError.self) { try await library.configureRoot(at: other.destination) }
        let copy = try await library.prepareModelFiles(configured)
        #expect(copy.modelID != sourceID)
        await library.release(copy); await library.release(sourceLease)
        try await library.shutdown()
    }

    @Test(arguments: [ModelStorageKind.external, .managed])
    func deletedExecutionCopyCanBeExplicitlyReplaced(storage: ModelStorageKind) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await f.library(); try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let first = try await library.prepareModelFiles(proposal)
        await library.release(first)
        try await library.deleteOwnedCopy(.init(rawValue: first.modelID.rawValue))
        await #expect(throws: ModelLibraryError.self) { _ = try await library.acquireKnownResource(f.request.model) }
        let selection = try await library.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
        let nextID = try await library.registerLocalFiles(selection, storage: storage, validatePrepared: nil)
        let next = try await library.acquire(nextID)
        #expect(next.modelID != first.modelID)
        #expect((next.reference.directory.path == f.source.path) == (storage == .external))
        if storage == .managed {
            #expect(try await library.preparationIdentity(for: next) == "ace-xl-f32-ssd-v1")
        }
        await library.release(next); try await library.shutdown()
    }

    @Test func ordinaryAdditionRetriesPublishedFilesWithOnlySaveSpace() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let fail = Mutex(true)
        var library: ModelLibrary? = try await f.library { point in
            if point == "prepared.beforeWrite", fail.withLock({ value in let old = value; value = false; return old }) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        try await library!.configureRoot(at: f.destination)
        let selection = try await library!.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
        await #expect(throws: (any Error).self) { _ = try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: nil) }
        let before = try #require(await library!.snapshot().resources.first { $0.record.storage == .managed })
        let root = try ModelDirectory(try #require(before.record.directory))
        let stage = try f.pendingContent()
        let tree = try stage.entries()
        try await library!.shutdown(); library = nil
        library = try await f.library(available: 64 * 1024 * 1024 + 1)
        #expect(await library!.snapshot().records.first { $0.id == before.record.id }?.registrationState == .unregistered)
        #expect(try await library!.localFileSpace(selection)?.additionalBytes == 0)
        let next = try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        #expect(next == before.record.id)
        let published = try root.child("D-ACE-F32-v1")
        #expect(published.identity.sameNode(stage.identity))
        #expect(try published.entries() == tree)
        try await library!.shutdown()
    }

    @Test func activePreparationRetainsSpaceUntilDrained() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let download = try LibraryFixture(payloadBytes: 1_048_576); defer { download.clean() }
        let gate = ACEPreparationGate()
        let derived = try ModelAttachment(f.entry).estimatedDerivedBytes(in: ModelDirectory(f.source))
        let available = derived + f.entry.totalBytes + 64 * 1024 * 1024
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, download.entry],
            availableBytesOverride: available,
            conversions: .fixture(f.entry, residency: .low, action: { _, source, destination in await gate.pause(); try f.prepare(source, destination) }))
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let preparing = Task { try await library.prepareModelFiles(proposal) }
        try await waitForTestState(.milliseconds(5000), poll: .milliseconds(10), onTimeout: { Issue.record($0) }) { await gate.entered }
        #expect(await gate.entered)
        do {
            _ = try await library.enqueueDownloads([download.entry.id], startIfIdle: false)
            Issue.record("Active conversion lost its space")
        } catch ModelLibraryError.insufficientSpace(let required, _) {
            #expect(required == derived + download.entry.totalBytes + 64 * 1024 * 1024)
        } catch { Issue.record("Unexpected failure: \(error)") }
        await gate.open()
        let lease = try await preparing.value
        let next = try await library.enqueueDownloads([download.entry.id], startIfIdle: false)
        #expect(next.count == 1)
        await library.release(lease)
        try await library.shutdown()
    }

    // The free-space override represents the instant of admission, not a dry run of a new conversion.
    @Test(arguments: [false, true])
    func midwayConversionCreditsOnlyTheBytesAlreadyWritten(cancel: Bool) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let next = try LibraryFixture(payloadBytes: 1_048_576); defer { next.clean() }
        let output = f.root.appendingPathComponent("conversion-fixture")
        try f.prepare(f.source, output)
        let layers = (0..<16).map { String(format: "layer-%03d.safetensors", $0) }
        let written = try layers.reduce(UInt64(0)) { sum, file in
            sum + UInt64(try Data(contentsOf: output.appendingPathComponent(file)).count)
        }
        let estimate = try ModelAttachment(f.entry).estimatedDerivedBytes(in: ModelDirectory(f.source))
        let reserved = estimate + next.entry.totalBytes + 64 * 1024 * 1024
        let available = reserved - written
        let phase = Mutex(0)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, next.entry],
            sourceBaseURL: URL(string: "http://127.0.0.1:1"), availableBytesOverride: available,
            conversions: .fixture(f.entry, residency: .low, action: { _, _, target in
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                phase.withLock { $0 = 1 }
                while phase.withLock({ $0 }) == 1 { try await Task.sleep(for: .milliseconds(5)) }
                for name in layers {
                    try FileManager.default.moveItem(at: output.appendingPathComponent(name),
                                                     to: target.appendingPathComponent(name))
                }
                phase.withLock { $0 = 3 }
                while phase.withLock({ $0 }) == 3 { try await Task.sleep(for: .milliseconds(5)) }
                for name in try FileManager.default.contentsOfDirectory(atPath: output.path) {
                    try FileManager.default.moveItem(at: output.appendingPathComponent(name),
                                                     to: target.appendingPathComponent(name))
                }
            }))
        try await library.configureRoot(at: f.destination)
        let request = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let task = Task { try await library.prepareModelFiles(request) }
        defer { task.cancel() }
        for _ in 0..<500 {
            if phase.withLock({ $0 }) == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(phase.withLock { $0 } == 1)
        do {
            _ = try await library.enqueueDownloads([next.entry.id], startIfIdle: false)
            Issue.record("Full conversion and download should not both fit")
        } catch ModelLibraryError.insufficientSpace(let required, let free) {
            #expect(required == reserved && free == available)
        }
        phase.withLock { $0 = 2 }
        for _ in 0..<500 {
            if phase.withLock({ $0 }) == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(phase.withLock { $0 } == 3)
        let accepted = try await library.enqueueDownloads([next.entry.id], startIfIdle: false)
        #expect(accepted.count == 1)
        if cancel {
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        } else {
            phase.withLock { $0 = 4 }
            let lease = try await task.value
            await library.release(lease)
        }
        let snapshot = await library.snapshot()
        #expect(snapshot.downloads.map(\.id) == accepted.map(\.id))
        #expect(snapshot.records.allSatisfy { $0.activeLeaseCount == 0 })
        _ = try ModelDirectory(f.source).verifyRequired(f.entry.files)
        try await library.shutdown()
    }

    @Test func queuedDownloadWaitsForCompletePreparationTransaction() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let download = try LibraryFixture(); defer { download.clean() }
        let server = try await LoopbackServer(download)
        let gate = ACEPreparationGate()
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, download.entry],
            transport: URLSessionModelRangeTransport(allowsLocalHTTP: true), sourceBaseURL: server.url,
            conversions: .fixture(f.entry, residency: .low, action: { _, source, destination in await gate.pause(); try f.prepare(source, destination) }))
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let preparing = Task { try await library.prepareModelFiles(proposal) }
        try await waitForTestState(.milliseconds(5000), poll: .milliseconds(10), onTimeout: { Issue.record($0) }) { await gate.entered }
        #expect(await gate.entered)
        let task = try await library.enqueueDownloads([download.entry.id])[0]
        #expect(await library.snapshot().downloads.first { $0.id == task.id }?.state == .queued)
        #expect(try server.eventRows().isEmpty)
        await gate.open()
        let lease = try await preparing.value
        _ = try await waitRecord(library, id: task.resourceID.modelID) { $0.state == .installed }
        #expect(!(try server.eventRows()).isEmpty)
        await library.release(lease); try await library.shutdown()
    }

    @Test func coldExecutionAliasPreservesFrozenModelAndActualCopyInRecord() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        var library: ModelLibrary? = try await f.library(); try await library!.configureRoot(at: f.destination)
        let proposal = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        let prepared = try await library!.prepareModelFiles(proposal)
        let actual = prepared.reference
        await library!.release(prepared); try await library!.shutdown(); library = nil
        try FileManager.default.moveItem(at: f.source, to: f.root.appendingPathComponent("source-isolated"))
        library = try await f.library()
        let base = ACERecordFixtureEngine(), engine = ModelLibraryInferenceEngine(base: base, library: library!)
        let run = try await engine.submit(f.request, backendID: "fixture")
        #expect(await base.model == actual)
        let record = try #require(await run.executionRecord())
        #expect(record.model == f.request.model && record.executionModel == actual)
        #expect(record.preparationIdentity == "ace-xl-f32-ssd-v1")
        #expect(record.modelIdentityToken == nil && record.executionModelIdentityToken == "checked-copy")
        #expect(try JSONDecoder().decode(InferenceExecutionRecord.self, from: JSONEncoder().encode(record)) == record)
        _ = await run.outcome()
        try await library!.shutdown()
    }

    @Test func completeStageSurvivesJournalWriteFailureColdOpenAndLowSpaceRetry() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let conversions = Mutex(0), fail = Mutex(true)
        var library: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry],
            conversions: .fixture(f.entry, residency: .low, action: { _, source, target in conversions.withLock { $0 += 1 }; try f.prepare(source, target) }),
            checkpoint: { point in
                if point == "attachmentPublication.beforeWrite", fail.withLock({ value in let old = value; value = false; return old }) {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            })
        try await library!.configureRoot(at: f.destination)
        let first = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        await #expect(throws: (any Error).self) { _ = try await library!.prepareModelFiles(first) }
        let pending = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.state.appendingPathComponent("ace-preparation.json"))) as? [String: Any])
        let leaf = try #require(pending["leaf"] as? String)
        let stage = try ModelDirectory(f.destination.appendingPathComponent(".d-model-library/Staging/" + leaf + "/Content"))
        let managed = try #require(await library!.snapshot().resources.first { $0.record.storage == .managed })
        let source = try ModelDirectory(try #require(managed.record.directory))
        let files = try ModelAttachment(f.entry).derivedFiles(in: stage, source: source)
        let identities = try stage.verify(files)
        await #expect(throws: ModelLibraryError.self) { try await library!.deleteOwnedCopy(managed.id) }
        try await library!.shutdown(); library = nil
        library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], availableBytesOverride: 0,
            conversions: .fixture(f.entry, residency: .low, action: { _, source, target in conversions.withLock { $0 += 1 }; try f.prepare(source, target) }))
        let retry = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(retry.additionalBytes == 0 && retry.requiredFreeBytes == 0 && retry.availableBytes == 0)
        let lease = try await library!.prepareModelFiles(retry)
        let published = try ModelDirectory(lease.reference.directory.appendingPathComponent("D-ACE-F32-v1"))
        #expect(try published.entries(expectedPaths: Set(identities.keys)) == identities)
        #expect(conversions.withLock { $0 } == 1)
        #expect(!FileManager.default.fileExists(atPath: f.state.appendingPathComponent("ace-preparation.json").path))
        #expect(!FileManager.default.fileExists(atPath: stage.url.path))
        await library!.release(lease); try await library!.shutdown()
    }

    @Test func converterFailureAfterCompleteContentRetainsColdRetryWithoutConversion() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let conversions = Mutex(0)
        var library: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry],
            conversions: .fixture(f.entry, residency: .low, action: { _, source, target in
                conversions.withLock { $0 += 1 }
                try f.prepare(source, target)
                // The provider may finish its atomic rename before parent fsync
                // reports a failure. Its return status is not output completeness.
                throw CocoaError(.fileWriteOutOfSpace)
            }))
        try await library!.configureRoot(at: f.destination)
        let first = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        do {
            _ = try await library!.prepareModelFiles(first)
            Issue.record("Expected the converter failure to remain visible")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
        }
        let pendingURL = f.state.appendingPathComponent("ace-preparation.json")
        let pendingData = try Data(contentsOf: pendingURL)
        let pendingObject = try JSONSerialization.jsonObject(with: pendingData)
        let pending = try #require(pendingObject as? [String: Any])
        let leaf = try #require(pending["leaf"] as? String)
        let stage = try ModelDirectory(f.destination.appendingPathComponent(".d-model-library/Staging/" + leaf + "/Content"))
        let managed = try #require(await library!.snapshot().resources.first { $0.record.storage == .managed })
        let sourceURL = try #require(managed.record.directory)
        let source = try ModelDirectory(sourceURL)
        let files = try ModelAttachment(f.entry).derivedFiles(in: stage, source: source)
        let identities = try stage.verify(files)
        #expect(identities.count == 34)
        #expect(!FileManager.default.fileExists(atPath: sourceURL.appendingPathComponent("D-ACE-F32-v1").path))
        #expect(!FileManager.default.fileExists(atPath: f.state.appendingPathComponent("ace-attachment.json").path))
        #expect(await library!.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        try await library!.shutdown(); library = nil

        library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], availableBytesOverride: 0,
            conversions: .fixture(f.entry, residency: .low, action: { _, _, _ in
                conversions.withLock { $0 += 1 }
                throw CocoaError(.fileWriteOutOfSpace)
            }))
        let retry = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(retry.additionalBytes == 0 && retry.requiredFreeBytes == 0 && retry.availableBytes == 0)
        let lease = try await library!.prepareModelFiles(retry)
        let published = try ModelDirectory(lease.reference.directory.appendingPathComponent("D-ACE-F32-v1"))
        #expect(published.identity.sameNode(stage.identity))
        #expect(try published.entries(expectedPaths: Set(identities.keys)) == identities)
        #expect(conversions.withLock { $0 } == 1)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
        #expect(!FileManager.default.fileExists(atPath: stage.url.path))
        await library!.release(lease); try await library!.shutdown()
    }

    @Test func incompleteFailedPreparationCleansOnlyItsOwnedStage() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], conversions: .fixture(f.entry, residency: .low, action: { _, _, target in
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data([1]).write(to: target.appendingPathComponent("layer-000.safetensors"))
            throw CocoaError(.fileWriteOutOfSpace)
        }))
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        await #expect(throws: (any Error).self) { _ = try await library.prepareModelFiles(proposal) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Staging").path).isEmpty)
        let copy = try #require(await library.snapshot().resources.first { $0.record.storage == .managed })
        _ = try ModelDirectory(try #require(copy.record.directory)).verifyRequired(f.entry.files)
        _ = try ModelDirectory(f.source).verifyRequired(f.entry.files)
        try await library.shutdown()
    }

    @Test func failedExplicitOriginalRebindDoesNotLeakAliasChangeIntoMemory() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let fail = Mutex(false)
        let library = try await f.library { point in
            if point == "executionCopy.beforeWrite", fail.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        }
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let lease = try await library.prepareModelFiles(proposal)
        await library.release(lease)
        try await library.deleteOwnedCopy(.init(rawValue: lease.modelID.rawValue))
        let selection = try await library.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
        fail.withLock { $0 = true }
        await #expect(throws: (any Error).self) { _ = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil) }
        let original = try #require(await library.snapshot().resources.first { $0.record.storage == .external })
        #expect(original.control.executionCopyID == lease.modelID)
        fail.withLock { $0 = false }
        let id = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        #expect(try await library.resolve(id).directory.path == f.source.path)
        try await library.shutdown()
    }

    @Test func cancellationDrainsConverterBeforeCleaningStageAndReleasingUses() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let progress = Mutex((started: false, drained: false))
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], conversions: .fixture(f.entry, residency: .low, action: { _, _, target in
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data([1]).write(to: target.appendingPathComponent("layer-000.safetensors"))
            progress.withLock { $0.started = true }
            defer { progress.withLock { $0.drained = true } }
            try await waitForTestCancellation(within: .seconds(60))
        }))
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let task = Task { try await library.prepareModelFiles(proposal) }
        for _ in 0..<500 {
            if progress.withLock({ $0.started }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(progress.withLock { $0.started })
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(progress.withLock { $0.drained })
        #expect(await library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Staging").path).isEmpty)
        _ = try ModelDirectory(f.source).verifyRequired(f.entry.files)
        try await library.shutdown()
    }

    @Test func coldRecoveryFinishesExactEmptyStageAfterOwnerRemoval() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let fail = Mutex(true)
        var library: ModelLibrary? = try await f.library { point in
            if point == "attachmentStage.afterOwnerRemoval", fail.withLock({ value in let old = value; value = false; return old }) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        try await library!.configureRoot(at: f.destination)
        let proposal = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        await #expect(throws: (any Error).self) { _ = try await library!.prepareModelFiles(proposal) }
        let record = try #require(await library!.snapshot().resources.first { $0.record.storage == .managed })
        let copy = try ModelDirectory(try #require(record.record.directory))
        let before = try copy.verifyRequired(ModelAttachment(f.entry).requiredFiles(in: copy))
        try await library!.shutdown(); library = nil
        library = try await f.library()
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Staging").path).isEmpty)
        #expect(try copy.requiredTree(paths: Set(before.files.keys)) == before)
        #expect(!FileManager.default.fileExists(atPath: f.state.appendingPathComponent("ace-attachment.json").path))
        try await library!.shutdown()
    }

    @Test func failedPreparationPreservesUnknownFilesAndAllKnownNeighbors() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], conversions: .fixture(f.entry, residency: .low, action: { _, _, target in
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data([1]).write(to: target.appendingPathComponent("layer-000.safetensors"))
            try Data([9]).write(to: target.appendingPathComponent("unknown.txt"))
            throw CocoaError(.fileWriteOutOfSpace)
        }))
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        await #expect(throws: ModelLibraryError.self) { _ = try await library.prepareModelFiles(proposal) }
        let pending = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.state.appendingPathComponent("ace-preparation.json"))) as? [String: Any])
        let leaf = try #require(pending["leaf"] as? String)
        let stage = f.destination.appendingPathComponent(".d-model-library/Staging/" + leaf)
        #expect(try Data(contentsOf: stage.appendingPathComponent("Content/unknown.txt")) == Data([9]))
        #expect(try Data(contentsOf: stage.appendingPathComponent("Content/layer-000.safetensors")) == Data([1]))
        #expect(FileManager.default.fileExists(atPath: stage.appendingPathComponent("owner").path))
        _ = try ModelDirectory(f.source).verifyRequired(f.entry.files)
        try await library.shutdown()
    }

}

private actor ACEPreparationGate {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func open() { continuation?.resume(); continuation = nil }
}
private actor ACERecordFixtureEngine: InferenceEngine {
    var model: ModelReference?
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        model = request.model
        var record = InferenceExecutionRecord(request: request,
            backend: .init(id: backendID, version: "fixture", capabilities: [.audioGeneration]), budget: 1)
        record.modelIdentityToken = "checked-copy"
        let completed = record
        return .init(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {},
            outcome: { .cancelled }, executionRecord: { completed })
    }
}
