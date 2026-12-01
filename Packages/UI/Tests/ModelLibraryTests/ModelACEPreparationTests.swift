import CryptoKit
import DInference
import Foundation
import Testing
import Synchronization
@testable import DWorkbench

private struct ACEFileFixture: Sendable {
    let root: URL, source: URL, state: URL, destination: URL
    let entry: ModelCatalogEntry
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func tensor(_ keys: [String]) throws -> Data {
        var offset = 0, header: [String: Any] = [:]
        for key in keys.sorted() { header[key] = ["dtype": "F32", "shape": [1], "data_offsets": [offset, offset + 4]]; offset += 4 }
        let raw = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var size = UInt64(raw.count).littleEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }; data += raw; data += Data(repeating: 0, count: offset); return data
    }
    init() throws {
        let temp = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        root = temp.appendingPathComponent("D-ACEFiles-" + UUID().uuidString)
        source = root.appendingPathComponent("source"); state = root.appendingPathComponent("state"); destination = root.appendingPathComponent("library")
        let prefix = ModelACEPreparation.checkpoint
        var contents: [String: Data] = ["tokenizer/config.json": Data("{}".utf8), "vae/weights.bin": Data([1, 2, 3]), "embedding/weights.bin": Data([4, 5])]
        var index: [String: String] = [:]
        for shard in 1...4 {
            let name = String(format: "model-%05d-of-00004.safetensors", shard)
            var keys = (0..<32).filter { $0 % 4 + 1 == shard }.map { "decoder.layers.\($0).weight" }
            if shard == 1 { keys.append("decoder.norm.weight") }
            for key in keys { index[key] = name }
            contents[prefix + name] = try Self.tensor(keys)
        }
        contents[prefix + "model.safetensors.index.json"] = try JSONSerialization.data(withJSONObject: ["weight_map": index], options: [.sortedKeys])
        contents[prefix + "config.json"] = Data("{\"num_hidden_layers\":32}".utf8)
        entry = .init(id: "ace-fixture", title: "ACE file closure CPU fixture", repository: "fixture/ace", revision: ModelACEPreparation.revision,
            files: contents.sorted { $0.key < $1.key }.map { .init(path: $0.key, size: UInt64($0.value.count), sha256: Self.digest($0.value)) },
            workflowProfileID: "d.music.ace-step-1.5-xl-sft", workflowIdentity: "music:" + ModelACEPreparation.revision)
        for (path, data) in contents {
            let target = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    }
    func prepare(_ source: URL, _ destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        var files: [[String: Any]] = []
        for index in -1..<32 {
            let name = index < 0 ? "resident.safetensors" : String(format: "layer-%03d.safetensors", index)
            let key = index < 0 ? "decoder.norm.weight" : "decoder.layers.\(index).weight"
            let targetKey = index < 0 ? "norm.weight" : "weight"
            let data = try Self.tensor([targetKey]); try data.write(to: destination.appendingPathComponent(name))
            files.append(["name": name, "size": data.count, "sha256": Self.digest(data), "parameters": [[
                "sourceKey": key, "sourceShard": String(format: "model-%05d-of-00004.safetensors", index < 0 ? 1 : index % 4 + 1),
                "targetKey": targetKey, "sourceShape": [1], "shape": [1], "dtype": "F32"]]])
        }
        let sourceFiles = entry.files.filter { $0.path.hasPrefix(ModelACEPreparation.checkpoint) }.map { ["path": $0.path, "size": $0.size, "sha256": $0.sha256] as [String: Any] }
        let manifest: [String: Any] = ["schemaVersion": 1, "layerCount": 32, "source": ["converter": ModelACEPreparation.recipe, "files": sourceFiles], "files": files]
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: destination.appendingPathComponent("manifest.json"))
    }
    func library(available: UInt64? = nil, checkpoint: @escaping @Sendable (String) throws -> Void = { _ in }) async throws -> ModelLibrary {
        try await ModelLibrary(stateDirectory: state, catalog: [entry], availableBytesOverride: available, acePreparation: { source, destination in try self.prepare(source, destination) }, checkpoint: checkpoint)
    }
    var request: InferenceRequest {
        .init(model: .init(directory: source, revision: entry.revision), input: .audio(.init(operation: .generate, prompt: "fixture", durationSeconds: 6, seed: 42,
            ace: .init(vocal: .instrumental, steps: 8, guidanceScale: 1, loadingStrategy: .ssdLayered))))
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
}

@Suite(.serialized) struct ModelACEPreparationTests {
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
        #expect(!FileManager.default.fileExists(atPath: f.source.appendingPathComponent(ModelACEPreparation.directory).path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Installations").path).isEmpty)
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
        let files = try ModelACEPreparation.requiredFiles(in: root, entry: f.entry)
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
        try f.prepare(f.source, f.source.appendingPathComponent(ModelACEPreparation.directory))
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
        await #expect(throws: ModelLibraryError.self) { try await library.clearRebuildableModelFiles(.init(rawValue: lease.modelID.rawValue)) }
        await library.release(lease)
        try await library.clearRebuildableModelFiles(.init(rawValue: lease.modelID.rawValue))
        #expect(!FileManager.default.fileExists(atPath: lease.reference.directory.appendingPathComponent(ModelACEPreparation.directory).path))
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
        let before = try root.requiredTree(paths: Set(ModelACEPreparation.requiredFiles(in: root, entry: f.entry).map(\.path)))
        let next = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(next.additionalBytes == 0 && next.alreadyAuthorized)
        let lease = try await library.prepareModelFiles(next)
        #expect(lease.modelID == first.record.id)
        #expect(try root.requiredTree(paths: Set(before.files.keys)) == before)
        await library.release(lease); try await library.shutdown()
    }

    @Test func firstDestinationAllowsOnlyTheConfirmedSourceLease() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, other.entry],
            acePreparation: { try f.prepare($0, $1) })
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
            #expect(try await library.preparationIdentity(for: next) == ModelACEPreparation.recipe)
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
        let files = try ModelACEPreparation.requiredFiles(in: root, entry: f.entry)
        let tree = try root.requiredTree(paths: Set(files.map(\.path)))
        try await library!.shutdown(); library = nil
        library = try await f.library(available: 64 * 1024 * 1024 + 1)
        #expect(try await library!.localFileSpace(selection)?.additionalBytes == 0)
        let next = try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        #expect(next == before.record.id)
        #expect(try root.requiredTree(paths: Set(tree.files.keys)) == tree)
        try await library!.shutdown()
    }

    @Test func queuedDownloadWaitsForCompletePreparationTransaction() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let download = try LibraryFixture(); defer { download.clean() }
        let server = try await LoopbackServer(download)
        let gate = ACEPreparationGate()
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, download.entry],
            transport: URLSessionModelRangeTransport(allowsLocalHTTP: true), sourceBaseURL: server.url,
            acePreparation: { source, destination in await gate.pause(); try f.prepare(source, destination) })
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let preparing = Task { try await library.prepareModelFiles(proposal) }
        for _ in 0..<500 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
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
        #expect(record.preparationIdentity == ModelACEPreparation.recipe)
        #expect(record.modelIdentityToken == nil && record.executionModelIdentityToken == "checked-copy")
        #expect(try JSONDecoder().decode(InferenceExecutionRecord.self, from: JSONEncoder().encode(record)) == record)
        _ = await run.outcome()
        try await library!.shutdown()
    }

    @Test func completeStageSurvivesJournalWriteFailureColdOpenAndLowSpaceRetry() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let conversions = Mutex(0), fail = Mutex(true)
        var library: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry],
            acePreparation: { source, target in conversions.withLock { $0 += 1 }; try f.prepare(source, target) },
            checkpoint: { point in
                if point == "aceAttachment.beforeWrite", fail.withLock({ value in let old = value; value = false; return old }) {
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
        let files = try ModelACEPreparation.derivedFiles(in: stage, source: source, entry: f.entry)
        let identities = try stage.verify(files)
        await #expect(throws: ModelLibraryError.self) { try await library!.deleteOwnedCopy(managed.id) }
        try await library!.shutdown(); library = nil
        library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], availableBytesOverride: 0,
            acePreparation: { source, target in conversions.withLock { $0 += 1 }; try f.prepare(source, target) })
        let retry = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(retry.additionalBytes == 0 && retry.requiredFreeBytes == 0 && retry.availableBytes == 0)
        let lease = try await library!.prepareModelFiles(retry)
        let published = try ModelDirectory(lease.reference.directory.appendingPathComponent(ModelACEPreparation.directory))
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
            acePreparation: { source, target in
                conversions.withLock { $0 += 1 }
                try f.prepare(source, target)
                // The provider may finish its atomic rename before parent fsync
                // reports a failure. Its return status is not output completeness.
                throw CocoaError(.fileWriteOutOfSpace)
            })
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
        let files = try ModelACEPreparation.derivedFiles(in: stage, source: source, entry: f.entry)
        let identities = try stage.verify(files)
        #expect(identities.count == 34)
        #expect(!FileManager.default.fileExists(atPath: sourceURL.appendingPathComponent(ModelACEPreparation.directory).path))
        #expect(!FileManager.default.fileExists(atPath: f.state.appendingPathComponent("ace-attachment.json").path))
        #expect(await library!.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        try await library!.shutdown(); library = nil

        library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], availableBytesOverride: 0,
            acePreparation: { _, _ in
                conversions.withLock { $0 += 1 }
                throw CocoaError(.fileWriteOutOfSpace)
            })
        let retry = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(retry.additionalBytes == 0 && retry.requiredFreeBytes == 0 && retry.availableBytes == 0)
        let lease = try await library!.prepareModelFiles(retry)
        let published = try ModelDirectory(lease.reference.directory.appendingPathComponent(ModelACEPreparation.directory))
        #expect(published.identity.sameNode(stage.identity))
        #expect(try published.entries(expectedPaths: Set(identities.keys)) == identities)
        #expect(conversions.withLock { $0 } == 1)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
        #expect(!FileManager.default.fileExists(atPath: stage.url.path))
        await library!.release(lease); try await library!.shutdown()
    }

    @Test func incompleteFailedPreparationCleansOnlyItsOwnedStage() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], acePreparation: { _, target in
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data([1]).write(to: target.appendingPathComponent("layer-000.safetensors"))
            throw CocoaError(.fileWriteOutOfSpace)
        })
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
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], acePreparation: { _, target in
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data([1]).write(to: target.appendingPathComponent("layer-000.safetensors"))
            progress.withLock { $0.started = true }
            defer { progress.withLock { $0.drained = true } }
            try await Task.sleep(for: .seconds(60))
        })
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
            if point == "aceStage.afterOwnerRemoval", fail.withLock({ value in let old = value; value = false; return old }) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        try await library!.configureRoot(at: f.destination)
        let proposal = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
        await #expect(throws: (any Error).self) { _ = try await library!.prepareModelFiles(proposal) }
        let record = try #require(await library!.snapshot().resources.first { $0.record.storage == .managed })
        let copy = try ModelDirectory(try #require(record.record.directory))
        let before = try copy.verifyRequired(ModelACEPreparation.requiredFiles(in: copy, entry: f.entry))
        try await library!.shutdown(); library = nil
        library = try await f.library()
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Staging").path).isEmpty)
        #expect(try copy.requiredTree(paths: Set(before.files.keys)) == before)
        #expect(!FileManager.default.fileExists(atPath: f.state.appendingPathComponent("ace-attachment.json").path))
        try await library!.shutdown()
    }

    @Test func failedPreparationPreservesUnknownFilesAndAllKnownNeighbors() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry], acePreparation: { _, target in
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data([1]).write(to: target.appendingPathComponent("layer-000.safetensors"))
            try Data([9]).write(to: target.appendingPathComponent("unknown.txt"))
            throw CocoaError(.fileWriteOutOfSpace)
        })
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
