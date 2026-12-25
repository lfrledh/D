import CryptoKit
import Darwin
import DInference
import Foundation
import Testing
import Synchronization
@testable import DWorkbench

private struct ACEFileFixture: Sendable {
    let root: URL, source: URL, state: URL, destination: URL
    let entry: ModelCatalogEntry
    static var temporaryDirectory: URL {
        ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func tensor(_ keys: [String]) throws -> Data {
        var offset = 0, header: [String: Any] = [:]
        for key in keys.sorted() { header[key] = ["dtype": "F32", "shape": [1], "data_offsets": [offset, offset + 4]]; offset += 4 }
        let raw = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var size = UInt64(raw.count).littleEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }; data += raw; data += Data(repeating: 0, count: offset); return data
    }
    init(managedParent: URL? = nil) throws {
        let temp = Self.temporaryDirectory
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        root = try ModelDirectory.canonicalURL(temp).appendingPathComponent("D-ACEFiles-" + UUID().uuidString)
        source = root.appendingPathComponent("source"); state = root.appendingPathComponent("state", isDirectory: true)
        destination = managedParent?.appendingPathComponent("D-ACESetAside-" + UUID().uuidString)
            ?? root.appendingPathComponent("library")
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
    var installations: URL { destination.appendingPathComponent(".d-model-library/Installations") }
    var staging: URL { destination.appendingPathComponent(".d-model-library/Staging") }
    func pendingContent() throws -> ModelDirectory {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: state.appendingPathComponent("ace-preparation.json")))
        let intent = try #require(object as? [String: Any])
        let leaf = try #require(intent["leaf"] as? String)
        return try ModelDirectory(staging.appendingPathComponent(leaf + "/Content"))
    }
}

@Suite(.serialized) struct ModelACEPreparationTests {
    @Test func aceDecoderProvenanceAcceptsOnlyCompletePinnedHistoricalCode() throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let entry = ModelCatalogEntry(id: ModelACEPreparation.catalogID, title: f.entry.title,
            repository: "ACE-Step/acestep-v15-xl-sft", revision: f.entry.revision, files: f.entry.files,
            workflowProfileID: f.entry.workflowProfileID, workflowIdentity: f.entry.workflowIdentity)
        let derived = f.source.appendingPathComponent(ModelACEPreparation.directory)
        try f.prepare(f.source, derived)
        let root = try ModelDirectory(f.source)
        let path = derived.appendingPathComponent("manifest.json")
        var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var source = try #require(manifest["source"] as? [String: Any])
        let data = try #require(source["files"] as? [[String: Any]])
        let code: [[String: Any]] = ModelACEPreparation.legacyCode.map {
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
            let required = try ModelACEPreparation.requiredFiles(in: root, entry: entry)
            #expect(required.count == entry.files.count + 34)
            #expect(required.allSatisfy { !$0.path.hasSuffix(".py") })
            #expect(try Data(contentsOf: path) == before)
        }
        var changed = code
        changed[0]["sha256"] = String(repeating: "0", count: 64)
        for rows in [data + changed, data + Array(code.dropLast()), Array(data.dropLast()) + code] {
            try write(rows)
            #expect(throws: ModelLibraryError.self) {
                try ModelACEPreparation.requiredFiles(in: root, entry: entry)
            }
        }
    }

    // A queue held for later still reserves its writes when the user decides
    // whether to prepare an original. The two confirmations must agree.
    @Test func r5PreparationQuoteIncludesQueueBesideOriginalAndDerivedWrites() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let download = try LibraryFixture(); defer { download.clean() }
        let derived = try ModelACEPreparation.estimatedDerivedBytes(in: ModelDirectory(f.source))
        let available = f.entry.totalBytes + derived + 64 * 1024 * 1024
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, download.entry],
            availableBytesOverride: available, acePreparation: { source, target in try f.prepare(source, target) })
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
        let stage = try f.pendingContent()
        let before = try stage.entries()
        #expect(!FileManager.default.fileExists(atPath: root.url.appendingPathComponent(ModelACEPreparation.directory).path))
        let next = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        #expect(next.additionalBytes == 0 && next.alreadyAuthorized)
        let lease = try await library.prepareModelFiles(next)
        #expect(lease.modelID == first.record.id)
        let published = try root.child(ModelACEPreparation.directory)
        #expect(published.identity.sameNode(stage.identity))
        #expect(try published.entries() == before)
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
        let stage = try f.pendingContent()
        let tree = try stage.entries()
        try await library!.shutdown(); library = nil
        library = try await f.library(available: 64 * 1024 * 1024 + 1)
        #expect(await library!.snapshot().records.first { $0.id == before.record.id }?.registrationState == .unregistered)
        #expect(try await library!.localFileSpace(selection)?.additionalBytes == 0)
        let next = try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        #expect(next == before.record.id)
        let published = try root.child(ModelACEPreparation.directory)
        #expect(published.identity.sameNode(stage.identity))
        #expect(try published.entries() == tree)
        try await library!.shutdown()
    }

    @Test(arguments: [false, true])
    func conversionSpaceCountsOnlyOwnedAllocatedBytes(wan: Bool) throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let base = try ModelDirectory(f.root)
        let leaf = wan ? ".d-wan-preparing-" + UUID().uuidString : nil
        let relative = (leaf.map { $0 + "/text" }) ?? ".ace-convert-test/.ace-prepare-test"
        let dir = f.root.appendingPathComponent(relative)
        let file = dir.appendingPathComponent(wan ? "0000.safetensors" : "resident.safetensors")
        // ACE private containers have only a receipt before conversion.
        let owned = wan ? base : try base.child("isolated", create: true)
        let scope = owned.url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        if wan {
            let tokenizer = scope.deletingLastPathComponent().appendingPathComponent("tokenizer")
            try FileManager.default.createDirectory(at: tokenizer, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 65536).write(to: tokenizer.appendingPathComponent("0000.safetensors"))
        }
        let output = scope.appendingPathComponent(file.lastPathComponent)
        func read() -> UInt64 { owned.allocatedConversionBytes(wanLeaf: leaf, on: base.identity.device) }
        #expect(read() == 0)
        try Data(repeating: 7, count: 131072).write(to: output)
        #expect(read() == 131072)
        #expect(owned.allocatedConversionBytes(wanLeaf: leaf, on: -1) == 0)
        try FileManager.default.linkItem(at: output, to: scope.appendingPathComponent("alias"))
        #expect(read() == 0)
    }

    @Test func activePreparationRetainsSpaceUntilDrained() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let download = try LibraryFixture(payloadBytes: 1_048_576); defer { download.clean() }
        let gate = ACEPreparationGate()
        let derived = try ModelACEPreparation.estimatedDerivedBytes(in: ModelDirectory(f.source))
        let available = derived + f.entry.totalBytes + 64 * 1024 * 1024
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, download.entry],
            availableBytesOverride: available,
            acePreparation: { source, destination in await gate.pause(); try f.prepare(source, destination) })
        try await library.configureRoot(at: f.destination)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        let preparing = Task { try await library.prepareModelFiles(proposal) }
        for _ in 0..<500 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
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
        let estimate = try ModelACEPreparation.estimatedDerivedBytes(in: ModelDirectory(f.source))
        let reserved = estimate + next.entry.totalBytes + 64 * 1024 * 1024
        let available = reserved - written
        let phase = Mutex(0)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, next.entry],
            sourceBaseURL: URL(string: "http://127.0.0.1:1"), availableBytesOverride: available,
            acePreparation: { _, target in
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
            })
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


@Suite(.serialized) struct ModelACERecoveryTests {
    enum Fault: String, CaseIterable, Sendable {
        case attachmentOwner, attachmentSource, attachmentStage, attachmentClosure, attachmentPublished
        case attachmentIntent, attachmentMarker, attachmentUnknownStage, attachmentSave, attachmentCorrupt, attachmentOrphan
        case attachmentUnsafeAddress, attachmentSize, attachmentMove, attachmentIndexRename, attachmentPublishPermission, attachmentRetirePermission
        case cleanupOwner, cleanupSource, cleanupDerived, cleanupClosure, cleanupSave, cleanupCorrupt, cleanupOrphan, cleanupRetirePermission
        case cleanupIndexRename, cleanupOccupiedSlot

        var cleanup: Bool { rawValue.hasPrefix("cleanup") }
        var libraryWide: Bool { [.attachmentCorrupt, .attachmentOrphan, .cleanupCorrupt, .cleanupOrphan].contains(self) }
        var cause: String {
            switch self {
            case .attachmentOwner, .attachmentIntent, .attachmentMarker, .attachmentUnsafeAddress, .cleanupDerived, .cleanupOccupiedSlot: "model.failure.publicationOwnerChanged"
            case .attachmentSource, .cleanupSource: "model.failure.sourceReverificationRequired"
            case .attachmentStage, .attachmentSize: "model.failure.preparedRecoveryFilesChanged"
            case .attachmentClosure, .attachmentPublished: "model.failure.publishedPreparedModelChanged"
            case .attachmentUnknownStage: "model.failure.copyUnknownStagingRetained"
            case .attachmentSave, .attachmentMove, .attachmentIndexRename, .cleanupSave, .cleanupIndexRename: "modelManagement.operationFailed"
            case .attachmentCorrupt, .cleanupCorrupt: "model.failure.preparedRecoveryInvalid"
            case .attachmentOrphan, .cleanupOrphan: "model.failure.modelRecordMissing"
            case .cleanupOwner: "model.failure.modelLeaseActive"
            case .cleanupClosure: "model.failure.deletionDirectoryChanged"
            case .attachmentPublishPermission: "model.fileFailure.recoverPreparedPublication"
            case .attachmentRetirePermission, .cleanupRetirePermission: "model.fileFailure.removeEmptyModelSubdirectory"
            }
        }
    }

    @Test(arguments: Fault.allCases.filter { geteuid() != 0 || !$0.rawValue.hasSuffix("Permission") })
    func coldRecoveryIsolatesFaultAndKeepsFiles(_ fault: Fault) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(fault, fixture: f, other: other)
        let repair = try damage(fault, fixture: f, setup: setup)
        var needsRepair = true
        defer { if needsRepair { try? repair() } }
        let before = try fingerprint(f)
        let blockedCheckpoint: String? = switch fault {
        case .attachmentSave: "prepared.beforeWrite"
        case .attachmentMove: "aceAttachment.afterMove"
        case .attachmentIndexRename: "aceAttachment.beforeIndexRename"
        case .cleanupSave: "aceCleanup.beforeWrite"
        case .cleanupIndexRename: "aceCleanup.beforeIndexRename"
        default: nil
        }
        var library: ModelLibrary? = try await open(f, other) { point in
            if point == blockedCheckpoint {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let snapshot = await library!.checkAvailability()
        if fault.libraryWide {
            #expect(snapshot.aceRecoveryIssue?.code == fault.cause)
            #expect(snapshot.aceRecoveryModelIDs.isEmpty)
            #expect(snapshot.records.allSatisfy { $0.availability == .available })
            await expectBlock("model.library.recoveryPending", cause: fault.cause) {
                try await library!.clearRebuildableModelFiles(.init(rawValue: setup.id.rawValue))
            }
            if fault.cleanup {
                let indexURL = f.state.appendingPathComponent("index.json")
                let index = try Data(contentsOf: indexURL)
                let reuse = try #require(await library!.modelFilePreparation(for: f.request, entryToken: UUID()))
                #expect(reuse.reusableCopyID == setup.id && reuse.additionalBytes == 0 && reuse.alreadyAuthorized)
                let reused = try await library!.prepareModelFiles(reuse)
                #expect(reused.modelID == setup.id)
                #expect(try await library!.preparationIdentity(for: reused) == ModelACEPreparation.recipe)
                await library!.release(reused)
                let local = try await library!.inspectLocalFiles(at: f.source, catalogID: f.entry.id, validatePrepared: nil)
                #expect(try await library!.registerLocalFiles(local, storage: .managed, validatePrepared: nil) == setup.id)
                let installed = try await library!.acquire(setup.id)
                let alreadyPrepared = InferenceRequest(model: installed.reference, input: f.request.input)
                #expect(try await library!.modelFilePreparation(for: alreadyPrepared, entryToken: UUID()) == nil)
                await library!.release(installed)
                #expect(try Data(contentsOf: indexURL) == index)
            } else {
                await expectBlock("model.library.recoveryPending", cause: fault.cause) {
                    _ = try await library!.modelFilePreparation(for: f.request, entryToken: UUID())
                }
            }
        } else {
            let id = fault == .cleanupOwner ? setup.originalID : setup.id
            let blocked = try #require(snapshot.records.first { $0.id == id })
            #expect(snapshot.aceRecoveryIssue == nil)
            #expect(snapshot.aceRecoveryModelIDs == [id])
            #expect(blocked.availability == .unavailable && blocked.errorCode == fault.cause)
            #expect(snapshot.records.filter { $0.id != id }.allSatisfy { $0.availability == .available })
            #expect(!snapshot.runnableResources(identity: f.entry.workflowIdentity ?? "").contains { $0.record.id == id })
            await expectBlock("model.failure.recoveryPendingForModel", cause: fault.cause) { _ = try await library!.acquire(id) }
        }
        try await expectHealthyModelRuns(setup.healthyID, in: library!)
        #expect(try fingerprint(f) == before)

        try await library!.shutdown(); library = nil
        try repair()
        needsRepair = false
        library = try await open(f, other)
        let recovered = await library!.snapshot()
        #expect(recovered.aceRecoveryIssue == nil && recovered.aceRecoveryModelIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        let result = try await library!.resolve(setup.id)
        #expect(FileManager.default.fileExists(atPath: result.directory.appendingPathComponent(ModelACEPreparation.directory).path) == !fault.cleanup)
        _ = try ModelDirectory(f.source).verifyRequired(f.entry.files)
        try await library!.shutdown()
    }

    @Test(arguments: ["undecodable", "legacyOwnerChanged", "scopedNameConflict", "secondJournal"])
    func changedOwnedJournalBecomesLibraryAmbiguity(_ change: String) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let fresh = try ACEFileFixture(); defer { fresh.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.cleanupDerived, fixture: f, other: other)
        _ = try damage(.cleanupDerived, fixture: f, setup: setup)
        let journal: URL
        if change == "scopedNameConflict" || change == "secondJournal" {
            journal = f.state.appendingPathComponent("ace-cleanup." + setup.id.description + ".json")
            try FileManager.default.moveItem(at: setup.journal, to: journal)
        } else {
            journal = setup.journal
        }
        var library: ModelLibrary? = try await open(f, other)
        #expect(await library!.snapshot().aceRecoveryModelIDs == [setup.id])
        let cause: String
        if change == "undecodable" {
            try Data("{truncated".utf8).write(to: journal, options: .atomic)
            cause = "model.failure.preparedRecoveryInvalid"
        } else if change == "secondJournal" {
            try Data(contentsOf: journal).write(to: setup.journal, options: .withoutOverwriting)
            cause = "model.failure.publicationOwnerChanged"
        } else {
            var changed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
            changed["id"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(setup.healthyID), options: [.fragmentsAllowed])
            try JSONSerialization.data(withJSONObject: changed).write(to: journal, options: .atomic)
            cause = "model.failure.publicationOwnerChanged"
        }
        let before = try fingerprint(f)
        let installed = try await library!.acquire(setup.id)
        #expect(try await library!.preparationIdentity(for: installed) == ModelACEPreparation.recipe)
        await library!.release(installed)
        let snapshot = await library!.snapshot()
        #expect(snapshot.aceRecoveryModelIDs.isEmpty && snapshot.aceFinalizationIssues.isEmpty)
        #expect(snapshot.aceRecoveryIssue?.code == cause)
        try await expectHealthyModelRuns(setup.healthyID, in: library!)

        let newSelection = try await library!.inspectLocalFiles(at: fresh.source, catalogID: f.entry.id, validatePrepared: nil)
        await expectBlock("model.library.recoveryPending", cause: cause) {
            _ = try await library!.registerLocalFiles(newSelection, storage: .managed, validatePrepared: nil)
        }
        await expectBlock("model.library.recoveryPending", cause: cause) {
            try await library!.clearRebuildableModelFiles(.init(rawValue: setup.id.rawValue))
        }
        #expect(try fingerprint(f) == before)
        try await library!.shutdown(); library = nil

        if change == "scopedNameConflict" || change == "secondJournal" {
            let reopened = try await open(f, other)
            let cold = await reopened.snapshot()
            #expect(cold.aceRecoveryIssue?.code == cause && cold.aceRecoveryModelIDs.isEmpty)
            let lease = try await reopened.acquire(setup.id)
            await reopened.release(lease)
            try await expectHealthyModelRuns(setup.healthyID, in: reopened)
            #expect(try fingerprint(f) == before)
            try await reopened.shutdown()
        }
    }

    @Test(arguments: [Fault.attachmentIntent, .cleanupDerived])
    func targetedOperationsRetryWithoutBlockingOtherModels(_ fault: Fault) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let secondACE = try ACEFileFixture(); defer { secondACE.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(fault, fixture: f, other: other)
        let repair = try damage(fault, fixture: f, setup: setup)
        let before = try fingerprint(f, only: [setup.installed, f.source, f.staging])
        let badJournal = try Data(contentsOf: setup.journal)
        let library = try await open(f, other)
        #expect(await library.snapshot().aceRecoveryRecord == nil)
        let resource = ModelResourceID(rawValue: setup.id.rawValue)
        let x = try await library.inspectLocalFiles(at: setup.installed, catalogID: f.entry.id, validatePrepared: nil)
        let blocked = "model.failure.recoveryPendingForModel"
        await expectBlock(blocked, cause: fault.cause) { try await library.remove(setup.id) }
        await expectBlock(blocked, cause: fault.cause) { try await library.deleteOwnedCopy(resource) }
        await expectBlock(blocked, cause: fault.cause) { _ = try await library.registerLocalFiles(x, storage: .managed, validatePrepared: nil) }
        await expectBlock(blocked, cause: fault.cause) { try await library.clearRebuildableModelFiles(resource) }
        await expectBlock(blocked, cause: fault.cause) {
            _ = try await library.acquireKnownResource(.init(directory: setup.installed, revision: f.entry.revision))
        }

        let y = try await library.copyExistingToLibrary(setup.healthyID)
        try await library.deleteOwnedCopy(.init(rawValue: y.rawValue))
        try await library.remove(setup.healthyID)
        let local = try await library.inspectLocalFiles(at: other.source, catalogID: other.entry.id, validatePrepared: nil)
        let replacement = try await library.registerLocalFiles(local, storage: .external, validatePrepared: nil)
        #expect(try await library.resolve(replacement).revision == other.entry.revision)
        // A second ACE installation can prepare and clear with the legacy
        // journal slot pinned by X, even when both use the same catalog recipe.
        let localACE = try await library.inspectLocalFiles(at: secondACE.source, catalogID: f.entry.id, validatePrepared: nil)
        let otherACE = try await library.registerLocalFiles(localACE, storage: .managed, validatePrepared: nil)
        try await library.clearRebuildableModelFiles(.init(rawValue: otherACE.rawValue))
        #expect(try Data(contentsOf: setup.journal) == badJournal)
        #expect(try fingerprint(f, only: [setup.installed, f.source, f.staging]) == before)

        try repair()
        let lease = try await library.acquire(setup.id)
        #expect(await library.snapshot().aceRecoveryModelIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        await library.release(lease)
        // Retired and active URLs can differ only by a trailing slash on
        // reconnect. A unique current owner must work again after recovery.
        let legacy = ModelReference(directory: setup.installed, revision: f.entry.revision)
        let recovered = try #require(try await library.acquireKnownResource(legacy))
        #expect(recovered.modelID == setup.id)
        await library.release(recovered)
        try await library.shutdown()
    }

    @Test(arguments: ["undecodable", "missingID", "orphan", "filenameConflict", "coexistingRecords"])
    func setAsideLibraryRecoveryPreservesBytesAndUnblocksNewPreparation(_ fault: String) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let fresh = try ACEFileFixture(); defer { fresh.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let pending = try await makePending(.cleanupSave, fixture: f, other: other)
        let scoped = f.state.appendingPathComponent("ace-cleanup." + pending.id.description + ".json")
        let journal: URL
        switch fault {
        case "undecodable":
            _ = try damage(.cleanupCorrupt, fixture: f, setup: pending)
            journal = pending.journal
        case "missingID":
            var payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: pending.journal)) as? [String: Any])
            payload["id"] = nil
            try JSONSerialization.data(withJSONObject: payload).write(to: pending.journal)
            journal = pending.journal
        case "orphan":
            _ = try damage(.cleanupOrphan, fixture: f, setup: pending)
            journal = pending.journal
        case "filenameConflict":
            _ = try damage(.cleanupOwner, fixture: f, setup: pending)
            try FileManager.default.moveItem(at: pending.journal, to: scoped)
            journal = scoped
        default:
            try Data(contentsOf: pending.journal).write(to: scoped, options: .withoutOverwriting)
            journal = scoped
        }
        let bytes = try Data(contentsOf: journal)
        let journalIdentity = try ModelDirectory(f.state).fileIdentity(journal.lastPathComponent)
        let modelFiles = try fingerprint(f, only: [f.installations, f.source, other.source])
        let originalFiles = try ModelDirectory(pending.installed).entries()
        var library: ModelLibrary? = try await open(f, other)
        let before = await library!.snapshot()
        #expect(before.aceRecoveryIssue != nil)
        #expect(before.aceRecoveryModelIDs.isEmpty)
        let record = try #require(before.aceRecoveryRecord)
        #expect(try await library!.recoveryRecordRevealURL(record) == journal)
        let healthy = try await library!.acquire(pending.healthyID)
        let selection = try await library!.inspectLocalFiles(at: fresh.source, catalogID: f.entry.id, validatePrepared: nil)
        let confirmation = try await library!.confirmableACESetAside(record)
        try await library!.setAsideACERecoveryRecord(confirmation)
        let after = await library!.snapshot()
        #expect(after.aceRecoveryIssue == nil && after.aceRecoveryRecord == nil)
        #expect(after.aceRecoveryModelIDs == (fault == "coexistingRecords" ? [pending.id] : []))
        #expect(after.records.first { $0.id == healthy.modelID }?.activeLeaseCount == 1)
        await library!.release(healthy)
        let archive = try onlySetAsideDirectory(f)
        let moved = archive.appendingPathComponent(journal.lastPathComponent)
        let movedBytes = try Data(contentsOf: moved)
        #expect(movedBytes == bytes)
        #expect(ACEFileFixture.digest(movedBytes) == ACEFileFixture.digest(bytes))
        let movedIdentity = try ModelDirectory(archive).fileIdentity(moved.lastPathComponent)
        #expect(movedIdentity.sameNode(journalIdentity))
        #expect(movedIdentity.modifiedSeconds == journalIdentity.modifiedSeconds)
        #expect(movedIdentity.modifiedNanoseconds == journalIdentity.modifiedNanoseconds)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(try await library!.recoveryRecordRevealURL(record) == f.state)
        #expect(try String(contentsOf: archive.appendingPathComponent("README.txt"), encoding: .utf8).contains(journal.path))
        #expect(try fingerprint(f, only: [f.installations, f.source, other.source]) == modelFiles)
        #expect(try ModelDirectory(pending.installed).entries() == originalFiles)

        let newID = try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        let newLease = try await library!.acquire(newID)
        #expect(try await library!.preparationIdentity(for: newLease) == ModelACEPreparation.recipe)
        await library!.release(newLease)
        if fault == "coexistingRecords" {
            #expect(FileManager.default.fileExists(atPath: pending.journal.path))
            let recovered = try await library!.acquire(pending.id)
            await library!.release(recovered)
            #expect(await library!.snapshot().aceRecoveryModelIDs.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: pending.journal.path))
        }
        try await library!.shutdown(); library = nil
        let reopened = try await open(f, other)
        #expect(await reopened.snapshot().aceRecoveryIssue == nil)
        #expect(try Data(contentsOf: moved) == bytes)
        try await reopened.shutdown()
    }

    @Test func largeUndecodableRecordCanFinishAfterInterruptedRename() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        var library: ModelLibrary? = try await f.library()
        try await library!.configureRoot(at: f.destination)
        try await library!.shutdown(); library = nil
        let bytes = Data(repeating: 0xFF, count: 4 * 1024 * 1024 + 1)
        let journal = f.state.appendingPathComponent("ace-preparation.json")
        try bytes.write(to: journal, options: .withoutOverwriting)
        library = try await f.library { phase in
            if phase == "aceSetAside.afterJournalMove" || phase == "aceSetAside.beforeRestore" {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        let initial = try #require(await library!.snapshot().aceRecoveryRecord)
        let move = try await library!.confirmableACESetAside(initial)
        #expect(move.stage == nil)
        do {
            try await library!.setAsideACERecoveryRecord(move)
            Issue.record("Expected the interrupted rename to require recovery")
        } catch {
            #expect(await library!.snapshot().aceRecoveryIssue != nil)
        }
        try await library!.shutdown(); library = nil
        let reopened = try await f.library()
        let record = try #require(await reopened.snapshot().aceRecoveryRecord)
        let retry = try await reopened.confirmableACESetAside(record)
        #expect(retry.journalArchived)
        try await reopened.setAsideACERecoveryRecord(retry)
        #expect(await reopened.snapshot().aceRecoveryRecord == nil)
        let archive = try onlySetAsideDirectory(f)
        #expect(try Data(contentsOf: archive.appendingPathComponent(journal.lastPathComponent)) == bytes)
        try await reopened.shutdown()
    }

    @Test func setAsideShowsActionableJournalBeforeAnEarlierBlockedRecord() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        var library: ModelLibrary? = try await f.library()
        try await library!.configureRoot(at: f.destination)
        try await library!.shutdown(); library = nil
        let blocked = f.state.appendingPathComponent("ace-attachment.json")
        let eligible = f.state.appendingPathComponent("ace-cleanup.json")
        let alias = f.root.appendingPathComponent("attachment-hard-link")
        let blockedBytes = Data("blocked attachment".utf8)
        let eligibleBytes = Data("broken cleanup".utf8)
        try blockedBytes.write(to: blocked)
        try FileManager.default.linkItem(at: blocked, to: alias)
        try eligibleBytes.write(to: eligible)
        library = try await f.library()
        let before = try #require(await library!.snapshot().aceRecoveryRecord)
        #expect(before.canSetAside)
        #expect(try await library!.recoveryRecordRevealURL(before) == eligible)
        let confirmation = try await library!.confirmableACESetAside(before)
        try await library!.setAsideACERecoveryRecord(confirmation)
        let after = await library!.snapshot()
        let last = try #require(after.aceRecoveryRecord)
        #expect(last.name == blocked.lastPathComponent && !last.canSetAside)
        #expect(after.aceRecoveryIssue != nil)
        #expect(try Data(contentsOf: blocked) == blockedBytes)
        #expect(try Data(contentsOf: alias) == blockedBytes)
        let archive = try onlySetAsideDirectory(f)
        #expect(try Data(contentsOf: archive.appendingPathComponent(eligible.lastPathComponent)) == eligibleBytes)
        try await library!.shutdown()
    }

    @Test(arguments: ["success", "secondMove", "readme", "afterJournal", "incompleteRollback", "journalChangedAtCommit",
                      "interruptedAfterStage", "interruptedAfterJournal", "journalRelocatedDuringRollback"])
    func setAsideOwnedStageAndRestoreExactItemsOnFailure(_ outcome: String) async throws {
        try await exerciseOwnedStage(outcome, managedParent: nil)
    }

    @Test(.enabled("Requires two fixture volumes to verify independent same-volume renames.") {
        try ModelACERecoveryTests.hasDistinctSetAsideTestVolumes()
    }, arguments: ["success", "secondMove", "interruptedAfterStage", "interruptedAfterJournal", "incompleteRollback"])
    func setAsideOwnedStageOnSeparateVolume(_ outcome: String) async throws {
        try await exerciseOwnedStage(outcome, managedParent: ModelDirectory.canonicalURL(Self.setAsideTestVolume))
    }

    private func exerciseOwnedStage(_ outcome: String, managedParent: URL?) async throws {
        let f = try ACEFileFixture(managedParent: managedParent)
        defer {
            if managedParent != nil { try? FileManager.default.removeItem(at: f.destination) }
            f.clean()
        }
        if managedParent != nil {
            let stateDevice = try ModelDirectory(f.state.deletingLastPathComponent()).identity.device
            let modelDevice = try ModelDirectory(f.destination).identity.device
            try #require(stateDevice != modelDevice)
        }
        func recordsFolder(for modelFolder: URL) -> URL {
            managedParent == nil ? modelFolder : f.state.appendingPathComponent("Set Aside/" + modelFolder.lastPathComponent)
        }
        let other = try LibraryFixture(); defer { other.clean() }
        let pending = try await makePending(.attachmentSave, fixture: f, other: other)
        let stage = try f.pendingContent().url.deletingLastPathComponent()
        let journal = f.state.appendingPathComponent("ace-preparation.json")
        let intent = f.state.appendingPathComponent("ace-set-aside.json")
        let displacedJournal = f.root.appendingPathComponent("relocated-journal.json")
        // This case exercises a standalone preparation intent. The attachment
        // fixture is preserved outside the journal inventory.
        try FileManager.default.moveItem(at: pending.journal, to: f.root.appendingPathComponent("fixture-attachment.json"))
        var payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        payload["id"] = nil
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        try bytes.write(to: journal)
        let modelFiles = try fingerprint(f, only: [f.installations, f.source])
        let staged = try leafDigests(stage)
        let stageIdentity = try ModelDirectory(stage).identity
        let moveCount = Mutex(0)
        let restoreCount = Mutex(0)
        let displaced = Data("unrelated".utf8)
        var library: ModelLibrary? = try await open(f, other) { point in
            if point == "aceSetAside.beforeMove" {
                let move = moveCount.withLock { count in count += 1; return count }
                #expect(FileManager.default.fileExists(atPath: intent.path))
                #expect(try Data(contentsOf: journal) == bytes)
                #expect(FileManager.default.fileExists(atPath: stage.path) == (move == 1))
                if outcome == "secondMove", move == 2 { throw CocoaError(.fileWriteOutOfSpace) }
                if outcome == "journalChangedAtCommit", move == 2 { try displaced.write(to: journal, options: .atomic) }
            } else if point == "aceSetAside.beforeREADME", outcome == "readme" {
                throw CocoaError(.fileWriteOutOfSpace)
            } else if point == "aceSetAside.afterStageSync", outcome == "interruptedAfterStage" {
                throw CocoaError(.fileWriteUnknown)
            } else if point == "aceSetAside.afterJournalMove",
                      ["afterJournal", "incompleteRollback", "interruptedAfterJournal", "journalRelocatedDuringRollback"].contains(outcome) {
                throw CocoaError(.fileWriteOutOfSpace)
            } else if point == "aceSetAside.beforeRestore" {
                let restore = restoreCount.withLock { count in count += 1; return count }
                if outcome == "interruptedAfterStage" || outcome == "interruptedAfterJournal" {
                    // Preserve the durable on-disk layout a process interruption leaves.
                    throw CocoaError(.fileWriteNoPermission)
                }
                if outcome == "afterJournal" || outcome == "incompleteRollback" {
                    #expect(FileManager.default.fileExists(atPath: journal.path) == (restore == 2))
                    #expect(!FileManager.default.fileExists(atPath: stage.path))
                }
                if outcome == "incompleteRollback", restore == 1 {
                    try displaced.write(to: journal, options: .withoutOverwriting)
                }
                if outcome == "journalRelocatedDuringRollback", restore == 1 {
                    let setAside = f.staging.deletingLastPathComponent().appendingPathComponent("Set Aside")
                    let entries = try FileManager.default.contentsOfDirectory(at: setAside, includingPropertiesForKeys: nil)
                    let archive = try #require(entries.first)
                    try FileManager.default.moveItem(at: archive.appendingPathComponent(journal.lastPathComponent), to: displacedJournal)
                }
            }
        }
        let record = try #require(await library!.snapshot().aceRecoveryRecord)
        let confirmation = try await library!.confirmableACESetAside(record)
        #expect(confirmation.stage?.path == "Staging/" + stage.lastPathComponent)
        let interrupted = outcome.hasPrefix("interrupted")
        let incomplete = interrupted || ["incompleteRollback", "journalChangedAtCommit", "journalRelocatedDuringRollback"].contains(outcome)
        if outcome == "success" {
            try await library!.setAsideACERecoveryRecord(confirmation)
        } else {
            do {
                try await library!.setAsideACERecoveryRecord(confirmation)
                Issue.record("Expected a Set Aside failure")
            } catch {
                let issue = WorkflowIssue.presentation(for: error)
                #expect(issue?.code == (incomplete ? "modelManagement.operationFailed" : "model.library.setAsideFailed"))
                if incomplete {
                    let archive = try onlySetAsideDirectory(f)
                    let detail = try #require(issue?.arguments?["originalDiagnostic"])
                    #expect(!detail.localizedCaseInsensitiveContains("all files were put back"))
                    let verified: URL
                    switch outcome {
                    case "journalChangedAtCommit": verified = stage
                    case "journalRelocatedDuringRollback": verified = displacedJournal
                    case "incompleteRollback": verified = recordsFolder(for: archive).appendingPathComponent(journal.lastPathComponent)
                    default: verified = archive.appendingPathComponent(stage.lastPathComponent)
                    }
                    #expect(detail.contains(verified.path))
                    let note = try String(contentsOf: archive.appendingPathComponent("README.txt"), encoding: .utf8)
                    let records = recordsFolder(for: archive)
                    let recordsNote = try String(contentsOf: records.appendingPathComponent("README.txt"), encoding: .utf8)
                    #expect(recordsNote.contains(journal.path) && note.contains(stage.path))
                    if managedParent != nil {
                        #expect(note.contains(records.path) && recordsNote.contains(archive.path))
                        #expect(!note.contains(journal.path) && !recordsNote.contains(stage.path))
                    }
                    #expect(FileManager.default.fileExists(atPath: intent.path))
                    #expect(await library!.snapshot().aceRecoveryRecord?.canSetAside == false)
                } else {
                    #expect(!FileManager.default.fileExists(atPath: intent.path))
                    #expect(try Data(contentsOf: journal) == bytes)
                    #expect(await library!.snapshot().aceRecoveryRecord?.canSetAside == true)
                }
            }
            #expect(await library!.snapshot().aceRecoveryIssue != nil)
            if !interrupted {
                #expect(try leafDigests(stage) == staged)
                #expect(try ModelDirectory(stage).identity.sameNode(stageIdentity))
            }
        }

        if incomplete {
            let archive = try onlySetAsideDirectory(f)
            let movedStage = archive.appendingPathComponent(stage.lastPathComponent)
            let movedJournal = recordsFolder(for: archive).appendingPathComponent(journal.lastPathComponent)
            let reveal: URL
            switch outcome {
            case "interruptedAfterStage":
                #expect(try Data(contentsOf: journal) == bytes)
                #expect(!FileManager.default.fileExists(atPath: movedJournal.path))
                reveal = journal
            case "journalChangedAtCommit":
                #expect(try Data(contentsOf: journal) == displaced)
                #expect(!FileManager.default.fileExists(atPath: movedJournal.path))
                #expect(!FileManager.default.fileExists(atPath: movedStage.path))
                #expect(try leafDigests(stage) == staged)
                reveal = stage
                // This other file is independently actionable. The interrupted
                // transaction must still own the banner after reopening.
                try Data("unrelated broken record".utf8).write(
                    to: f.state.appendingPathComponent("ace-attachment.json"), options: .withoutOverwriting)
            case "journalRelocatedDuringRollback":
                #expect(try Data(contentsOf: displacedJournal) == bytes)
                #expect(!FileManager.default.fileExists(atPath: journal.path))
                #expect(!FileManager.default.fileExists(atPath: movedJournal.path))
                reveal = displacedJournal
            default:
                #expect(try Data(contentsOf: movedJournal) == bytes)
                if outcome == "incompleteRollback" { #expect(try Data(contentsOf: journal) == displaced) }
                reveal = movedJournal
            }
            let hot = try #require(await library!.snapshot().aceRecoveryRecord)
            #expect(try await library!.recoveryRecordRevealURL(hot).path == reveal.path)
            try await library!.shutdown(); library = nil
            library = try await open(f, other)
            let cold = await library!.snapshot()
            #expect(cold.aceRecoveryIssue?.code == "modelManagement.operationFailed")
            let diagnostic = try #require(cold.aceRecoveryIssue?.arguments?["originalDiagnostic"])
            #expect(diagnostic.contains(archive.path) && diagnostic.contains(reveal.path))
            #expect(!diagnostic.localizedCaseInsensitiveContains("all files were put back"))
            let reopenedRecord = try #require(cold.aceRecoveryRecord)
            #expect(reopenedRecord.name == journal.lastPathComponent)
            #expect(try await library!.recoveryRecordRevealURL(reopenedRecord).path == reveal.path)
            #expect(cold.aceRecoveryRecord?.canSetAside == interrupted)
            await expectBlock("model.library.recoveryPending", cause: "modelManagement.operationFailed") {
                try await library!.clearRebuildableModelFiles(.init(rawValue: pending.id.rawValue))
            }
            if interrupted {
                #expect(try leafDigests(movedStage) == staged)
                #expect(!FileManager.default.fileExists(atPath: stage.path))
                let resumed = try #require(cold.aceRecoveryRecord)
                let retry = try await library!.confirmableACESetAside(resumed)
                #expect(retry.stageArchived)
                #expect(retry.journalArchived == (outcome == "interruptedAfterJournal"))
                try await library!.setAsideACERecoveryRecord(retry)
                #expect(try onlySetAsideDirectory(f) == archive)
            } else {
                #expect(try leafDigests(stage) == staged)
                if outcome == "journalRelocatedDuringRollback" {
                    #expect(try Data(contentsOf: displacedJournal) == bytes)
                    #expect(!FileManager.default.fileExists(atPath: journal.path))
                } else {
                    #expect(try Data(contentsOf: journal) == displaced)
                }
                if outcome != "incompleteRollback" {
                    #expect(!FileManager.default.fileExists(atPath: movedJournal.path))
                }
                if outcome == "journalChangedAtCommit" {
                    #expect(diagnostic.contains(journal.path + " → location could not be verified"))
                }
            }
        }

        if outcome == "success" || interrupted {
            let archive = try onlySetAsideDirectory(f)
            let moved = archive.appendingPathComponent(stage.lastPathComponent)
            #expect(try Data(contentsOf: recordsFolder(for: archive).appendingPathComponent(journal.lastPathComponent)) == bytes)
            let records = recordsFolder(for: archive)
            #expect(try ModelDirectory(records).identity.device == ModelDirectory(f.state).identity.device)
            #expect(try ModelDirectory(archive).identity.device == stageIdentity.device)
            #expect(try ModelDirectory(records).fileIdentity(journal.lastPathComponent).sameNode(confirmation.record.identity!))
            if managedParent != nil {
                #expect(!FileManager.default.fileExists(atPath: records.appendingPathComponent(stage.lastPathComponent).path))
                #expect(!FileManager.default.fileExists(atPath: archive.appendingPathComponent(journal.lastPathComponent).path))
            }
            #expect(try leafDigests(moved) == staged)
            #expect(try ModelDirectory(moved).identity.sameNode(stageIdentity))
            #expect(!FileManager.default.fileExists(atPath: stage.path))
            #expect(!FileManager.default.fileExists(atPath: intent.path))
            #expect(await library!.snapshot().aceRecoveryIssue == nil)
        }
        let expectedMoves = outcome == "readme" ? 0 : (outcome == "interruptedAfterStage" ? 1 : 2)
        #expect(moveCount.withLock { $0 } == expectedMoves)
        #expect(try fingerprint(f, only: [f.installations, f.source]) == modelFiles)
        try await library!.shutdown()
    }

    @Test(arguments: ["outsideStaging", "shared", "symlink", "alias", "hardLink", "liveOwner", "changedRecord", "changedStage"])
    func setAsideProtectsUnownedStagingAndRejectsStaleConfirmation(_ scenario: String) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let pending = try await makePending(.attachmentSave, fixture: f, other: other)
        let content = try f.pendingContent().url
        let intent = f.state.appendingPathComponent("ace-preparation.json")
        let journal = pending.journal
        if scenario != "shared" {
            try FileManager.default.moveItem(at: intent, to: f.root.appendingPathComponent("fixture-intent.json"))
        }
        var payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        var stored = try #require(payload["record"] as? [String: Any])
        var record = try #require(stored["record"] as? [String: Any])
        record["id"] = nil; stored["record"] = record; payload["record"] = stored
        if scenario == "outsideStaging" { payload["stage"] = "Installations/" + pending.id.description }
        let linkedLeaf = "layer-000.safetensors"
        let externalLink = f.root.appendingPathComponent("outside-hard-link")
        if scenario == "symlink" || scenario == "alias" {
            let target = f.root.appendingPathComponent("symlink-target")
            try FileManager.default.moveItem(at: content, to: target)
            if scenario == "symlink" {
                try FileManager.default.createSymbolicLink(at: content, withDestinationURL: target)
            } else {
                let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                try URL.writeBookmarkData(bookmark, to: content)
                #expect(try content.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true)
            }
        } else if scenario == "hardLink" {
            try FileManager.default.linkItem(at: content.appendingPathComponent(linkedLeaf), to: externalLink)
        }
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        try bytes.write(to: journal)
        let library: ModelLibrary
        let liveLease: ModelUsageLease?
        if scenario == "liveOwner" {
            let value = try Data(contentsOf: content.appendingPathComponent(linkedLeaf))
            let entry = ModelCatalogEntry(id: "staged-owner", title: "Active fixture", repository: "fixture/staged",
                revision: String(repeating: "b", count: 40),
                files: [.init(path: linkedLeaf, size: UInt64(value.count), sha256: ACEFileFixture.digest(value))])
            library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, other.entry, entry])
            let owner = try await library.registerExisting(at: content, catalogID: entry.id)
            liveLease = try await library.acquire(owner)
        } else {
            library = try await open(f, other)
            liveLease = nil
        }
        let selected = try #require(await library.snapshot().aceRecoveryRecord)
        let confirmation = try await library.confirmableACESetAside(selected)
        let changed = scenario == "changedRecord" || scenario == "changedStage"
        #expect((confirmation.stage != nil) == changed)
        if scenario == "changedRecord" {
            try Data("replacement".utf8).write(to: journal, options: .atomic)
            #expect(try await library.recoveryRecordRevealURL(selected) == f.state)
        } else if scenario == "changedStage" {
            try Data("unowned".utf8).write(to: content.appendingPathComponent("unowned.txt"))
        }
        if changed {
            await #expect(throws: WorkflowIssue.self) { try await library.setAsideACERecoveryRecord(confirmation) }
            #expect(FileManager.default.fileExists(atPath: journal.path))
            #expect(await library.snapshot().aceRecoveryIssue != nil)
            #expect(!FileManager.default.fileExists(atPath: f.staging.deletingLastPathComponent().appendingPathComponent("Set Aside").path))
        } else {
            try await library.setAsideACERecoveryRecord(confirmation)
            let archive = try onlySetAsideDirectory(f)
            let readme = try String(contentsOf: archive.appendingPathComponent("README.txt"), encoding: .utf8)
            #expect(readme.contains("Not moved:"))
            #expect(readme.contains(scenario == "outsideStaging" ? "Installations/" + pending.id.description : content.path))
            #expect(try Data(contentsOf: archive.appendingPathComponent(journal.lastPathComponent)) == bytes)
        }
        if let liveLease {
            #expect(await library.snapshot().records.first { $0.id == liveLease.modelID }?.activeLeaseCount == 1)
            await library.release(liveLease)
        }
        if scenario == "hardLink" {
            #expect(try Data(contentsOf: externalLink) == Data(contentsOf: content.appendingPathComponent(linkedLeaf)))
            var info = stat()
            let status = lstat(externalLink.path, &info)
            #expect(status == 0 && info.st_nlink == 2)
        }
        #expect(FileManager.default.fileExists(atPath: content.path))
        #expect(FileManager.default.fileExists(atPath: pending.installed.path))
        try await library.shutdown()
    }

    @Test func setAsideRetainsUnknownFilesInOwnedContainer() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let pending = try await makePending(.attachmentSave, fixture: f, other: other)
        let stage = try f.pendingContent().url.deletingLastPathComponent()
        try FileManager.default.moveItem(at: pending.journal, to: f.root.appendingPathComponent("fixture-attachment.json"))
        let journal = f.state.appendingPathComponent("ace-preparation.json")
        var payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        payload["id"] = nil
        try JSONSerialization.data(withJSONObject: payload).write(to: journal)
        try Data("unrelated".utf8).write(to: stage.appendingPathComponent("unrelated.txt"), options: .withoutOverwriting)
        let staged = try ModelDirectory(stage).entries()
        let library = try await open(f, other)
        let selected = try #require(await library.snapshot().aceRecoveryRecord)
        let confirmation = try await library.confirmableACESetAside(selected)
        #expect(confirmation.stage == nil)
        try await library.setAsideACERecoveryRecord(confirmation)
        #expect(try ModelDirectory(stage).entries() == staged)
        let archive = try onlySetAsideDirectory(f)
        let note = try String(contentsOf: archive.appendingPathComponent("README.txt"), encoding: .utf8)
        #expect(note.contains("Not moved:") && note.contains(stage.path))
        try await library.shutdown()
    }

    @Test(arguments: ["registered", "retired"])
    func setAsideRetainsStageContainingRelocatedModelRoot(_ ownership: String) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let pending = try await makePending(.attachmentSave, fixture: f, other: other)
        let content = try f.pendingContent().url
        let stage = content.deletingLastPathComponent()
        let journal = f.state.appendingPathComponent("ace-preparation.json")
        try FileManager.default.moveItem(at: pending.journal, to: f.root.appendingPathComponent("fixture-attachment.json"))
        var payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        payload["id"] = nil
        try JSONSerialization.data(withJSONObject: payload).write(to: journal)
        let leaf = "layer-000.safetensors"
        let bytes = try Data(contentsOf: content.appendingPathComponent(leaf))
        let entry = ModelCatalogEntry(id: "relocated-owner", title: "Relocated fixture", repository: "fixture/relocated",
            revision: String(repeating: "c", count: 40),
            files: [.init(path: leaf, size: UInt64(bytes.count), sha256: ACEFileFixture.digest(bytes))])
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry, other.entry, entry])
        let record = try #require(await library.snapshot().aceRecoveryRecord)
        let baseline = try await library.confirmableACESetAside(record)
        #expect(baseline.stage?.path == "Staging/" + stage.lastPathComponent)
        let original = f.root.appendingPathComponent("registered-outside-staging")
        try FileManager.default.moveItem(at: content, to: original)
        let owner = try await library.registerExisting(at: original, catalogID: entry.id)
        let ownerIdentity = try ModelDirectory(original).identity
        if ownership == "retired" {
            let replacement = f.root.appendingPathComponent("replacement-outside-staging")
            try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
            try bytes.write(to: replacement.appendingPathComponent(leaf))
            try await library.rebind(owner, to: replacement)
        }
        try FileManager.default.moveItem(at: original, to: content)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(try ModelDirectory(content).identity.sameNode(ownerIdentity))
        let staged = try ModelDirectory(stage).entries()
        let confirmation = try await library.confirmableACESetAside(record)
        #expect(confirmation.stage == nil)
        #expect(confirmation.skippedStage?.contains("registered or retired model directory") == true)
        try await library.setAsideACERecoveryRecord(confirmation)
        let archive = try onlySetAsideDirectory(f)
        #expect(!FileManager.default.fileExists(atPath: archive.appendingPathComponent(stage.lastPathComponent).path))
        #expect(try ModelDirectory(stage).entries() == staged)
        try await library.shutdown()
    }

    private static var setAsideTestVolume: URL {
        ProcessInfo.processInfo.environment["D_TEST_ACE_SET_ASIDE_VOLUME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
    }

    private static func hasDistinctSetAsideTestVolumes() throws -> Bool {
        var stateParent = ACEFileFixture.temporaryDirectory
        while stateParent.path != "/", !FileManager.default.fileExists(atPath: stateParent.path) {
            stateParent = stateParent.deletingLastPathComponent()
        }
        let state = try ModelDirectory(ModelDirectory.canonicalURL(stateParent))
        let managed = try ModelDirectory(ModelDirectory.canonicalURL(setAsideTestVolume))
        return state.identity.device != managed.identity.device
    }

    @Test(.enabled("Requires distinct fixture volumes. Set D_TEST_ACE_SET_ASIDE_VOLUME to an existing directory on a second volume.") {
        try ModelACERecoveryTests.hasDistinctSetAsideTestVolumes()
    })
    func setAsideAcrossAvailableFixtureVolumesPreservesCorruptJournal() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let volume = try ModelDirectory.canonicalURL(Self.setAsideTestVolume)
        let fixtureDevice = try ModelDirectory(f.root).identity.device
        let destinationDevice = try ModelDirectory(volume).identity.device
        try #require(fixtureDevice != destinationDevice)
        let destination = volume.appendingPathComponent("D-ACESetAside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: destination) }
        var library: ModelLibrary? = try await f.library()
        try await library!.configureRoot(at: destination)
        try await library!.shutdown(); library = nil
        let journal = f.state.appendingPathComponent("ace-cleanup.json")
        let bytes = Data("{broken".utf8)
        try bytes.write(to: journal, options: .withoutOverwriting)
        let before = try ModelDirectory(f.state).fileIdentity(journal.lastPathComponent)
        library = try await f.library()
        let shown = try #require(await library!.snapshot().aceRecoveryRecord)
        let confirmation = try await library!.confirmableACESetAside(shown)
        #expect(confirmation.stage == nil)
        try await library!.setAsideACERecoveryRecord(confirmation)
        #expect(await library!.snapshot().aceRecoveryIssue == nil)
        let models = destination.appendingPathComponent(".d-model-library/Set Aside")
        let archives = try FileManager.default.contentsOfDirectory(at: models, includingPropertiesForKeys: nil)
        try #require(archives.count == 1)
        let stageArchive = try #require(archives.first)
        let records = f.state.appendingPathComponent("Set Aside/" + stageArchive.lastPathComponent)
        #expect(try ModelDirectory(records).fileIdentity(journal.lastPathComponent).sameNode(before))
        #expect(try Data(contentsOf: records.appendingPathComponent(journal.lastPathComponent)) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stageArchive.path) == ["README.txt"])
        #expect(try String(contentsOf: stageArchive.appendingPathComponent("README.txt"), encoding: .utf8).contains(records.path))
        #expect(try String(contentsOf: records.appendingPathComponent("README.txt"), encoding: .utf8).contains(stageArchive.path))
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        try await library!.shutdown()
    }

    private func onlySetAsideDirectory(_ fixture: ACEFileFixture) throws -> URL {
        let root = fixture.staging.deletingLastPathComponent().appendingPathComponent("Set Aside")
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(entries.count == 1)
        return try #require(entries.first)
    }

    @Test(arguments: ["aceCleanup.afterRename", "aceCleanup.beforeUnlink.layer-001.safetensors"])
    func committedCleanupKeepsSourceRunnableWhileRetirementRetries(_ point: String) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.cleanupSave, fixture: f, other: other)
        let prepared = setup.installed.appendingPathComponent(ModelACEPreparation.directory)
        let holding = f.staging.appendingPathComponent("ace-retired-" + setup.id.description)
        let preparedBytes = try leafDigests(prepared)
        let preparedRoot = try ModelDirectory(prepared).identity
        let sources = try fingerprint(f, only: [f.source, other.source])
        let journal = try Data(contentsOf: setup.journal)
        // An index after-rename fault fires before directory fsync or any unlink.
        // Also fault the first unlink on later attempts so a healthy model lease
        // cannot consume the evidence before the cold-retry check.
        var library: ModelLibrary? = try await open(f, other) { checkpoint in
            if checkpoint == point || (point == "aceCleanup.afterRename" && checkpoint == "aceCleanup.beforeUnlink.layer-000.safetensors") {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let state = await library!.snapshot()
        #expect(state.aceRecoveryModelIDs.isEmpty)
        #expect(state.aceFinalizationIssues[setup.id]?.code == (point == "aceCleanup.afterRename" ? "model.failure.publishedStateSyncIncomplete" : "modelManagement.operationFailed"))
        #expect(!FileManager.default.fileExists(atPath: prepared.path))
        #expect(try ModelDirectory(holding).identity.sameNode(preparedRoot))
        var remaining = preparedBytes
        if point != "aceCleanup.afterRename" { remaining.removeValue(forKey: "layer-000.safetensors") }
        #expect(try leafDigests(holding) == remaining)
        #expect(try Data(contentsOf: setup.journal) == journal)
        let sourceLease = try await library!.acquire(setup.id)
        #expect(try await library!.preparationIdentity(for: sourceLease) == nil)
        await library!.release(sourceLease)
        let otherLease = try await library!.acquire(setup.healthyID)
        await library!.release(otherLease)
        await #expect(throws: ModelLibraryError.self) { try await library!.remove(setup.id) }
        #expect(try leafDigests(holding) == remaining)
        #expect(try fingerprint(f, only: [f.source, other.source]) == sources)

        try await library!.shutdown(); library = nil
        library = try await open(f, other)
        #expect(await library!.snapshot().aceFinalizationIssues.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: holding.path))
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        _ = try ModelDirectory(setup.installed).verifyRequired(f.entry.files)
        #expect(try fingerprint(f, only: [f.source, other.source]) == sources)
        try await library!.shutdown()
    }

    @Test(arguments: [false, true])
    func retiredJournalDirectorySyncRetriesWithoutTouchingAnotherRecord(replaced: Bool) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.cleanupSave, fixture: f, other: other)
        let sourceDigests = try fingerprint(f, only: [f.source, other.source])
        let failSync = Mutex(true)
        let library = try await open(f, other) { point in
            if point == "aceJournal.beforeRetirementSync", failSync.withLock({ $0 }) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let first = await library.snapshot()
        #expect(first.aceRecoveryIssue == nil && first.aceRecoveryModelIDs.isEmpty)
        #expect(first.aceFinalizationIssues[setup.id] != nil)
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        try await expectHealthyModelRuns(setup.healthyID, in: library)
        let lease = try await library.acquire(setup.id)
        await library.release(lease)
        #expect(await library.snapshot().aceFinalizationIssues[setup.id] != nil)

        let replacement = Data("unrelated replacement".utf8)
        if replaced { try replacement.write(to: setup.journal, options: .withoutOverwriting) }
        failSync.withLock { $0 = false }
        let next = try await library.acquire(setup.id)
        await library.release(next)
        let settled = await library.snapshot()
        if replaced {
            #expect(try Data(contentsOf: setup.journal) == replacement)
            #expect(settled.aceRecoveryIssue?.code == "model.failure.publicationOwnerChanged")
        } else {
            #expect(settled.aceRecoveryIssue == nil && settled.aceFinalizationIssues.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        }
        #expect(try fingerprint(f, only: [f.source, other.source]) == sourceDigests)
        try await library.shutdown()
    }

    @Test(arguments: [false, true])
    func attachmentRetirementProtectsReplacedPreparationIntent(replaced: Bool) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.attachmentSave, fixture: f, other: other)
        let intent = f.state.appendingPathComponent("ace-preparation.json")
        let oldIntent = try Data(contentsOf: intent)
        let oldIdentity = try ModelDirectory(f.state).fileIdentity(intent.lastPathComponent)
        let original = try fingerprint(f, only: [f.source, other.source])
        let fail = Mutex(true)
        let library = try await open(f, other) { point in
            if point == "aceJournal.beforeRetirementSync", fail.withLock({ $0 }) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: intent.path))
        #expect(await library.snapshot().aceFinalizationIssues[setup.id] != nil)
        fail.withLock { $0 = false }
        if replaced { try oldIntent.write(to: intent, options: .withoutOverwriting) }
        let lease = try await library.acquire(setup.id)
        await library.release(lease)
        let result = await library.snapshot()
        if replaced {
            #expect(result.aceRecoveryIssue?.code == "model.failure.publicationOwnerChanged")
            #expect(try Data(contentsOf: intent) == oldIntent)
            #expect(try ModelDirectory(f.state).fileIdentity(intent.lastPathComponent) != oldIdentity)
        } else {
            #expect(result.aceRecoveryIssue == nil && result.aceFinalizationIssues.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
            try await library.clearRebuildableModelFiles(.init(rawValue: setup.id.rawValue))
            let request = InferenceRequest(model: lease.reference, input: f.request.input)
            let proposal = try #require(await library.modelFilePreparation(for: request, entryToken: UUID()))
            let rebuilt = try await library.prepareModelFiles(proposal)
            await library.release(rebuilt)
            #expect(await library.snapshot().aceRecoveryIssue == nil)
        }
        try await expectHealthyModelRuns(setup.healthyID, in: library)
        #expect(try fingerprint(f, only: [f.source, other.source]) == original)
        try await library.shutdown()
    }

    @Test(arguments: [false, true])
    func coldCleanupAcceptsLegacyPartialOrInterruptedMove(_ movedToHolding: Bool) async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.cleanupSave, fixture: f, other: other)
        let prepared = setup.installed.appendingPathComponent(ModelACEPreparation.directory)
        let holding = f.staging.appendingPathComponent("ace-retired-" + setup.id.description)
        if movedToHolding {
            // Simulate a stop after the same-volume move with the old index intact.
            try FileManager.default.moveItem(at: prepared, to: holding)
        } else {
            // Legacy cleanup could remove a verified leaf before publishing its index.
            try FileManager.default.removeItem(at: prepared.appendingPathComponent("layer-000.safetensors"))
        }
        let before = try fingerprint(f)
        var library: ModelLibrary? = try await open(f, other) { point in
            if point == "aceCleanup.beforeIndexRename" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        #expect(await library!.snapshot().aceRecoveryModelIDs == [setup.id])
        #expect(try fingerprint(f) == before)
        try await library!.shutdown(); library = nil

        library = try await open(f, other)
        #expect(await library!.snapshot().aceRecoveryModelIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: prepared.path))
        #expect(!FileManager.default.fileExists(atPath: holding.path))
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        _ = try ModelDirectory(f.source).verifyRequired(f.entry.files)
        _ = try ModelDirectory(setup.installed).verifyRequired(f.entry.files)
        try await library!.shutdown()
    }

    @Test func protectedLateLeafKeepsEveryPreparedFileIntact() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.cleanupSave, fixture: f, other: other)
        let prepared = setup.installed.appendingPathComponent(ModelACEPreparation.directory)
        let leaf = prepared.appendingPathComponent("resident.safetensors")
        #expect(chflags(leaf.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(leaf.path, 0) }
        try updateFixtureIdentity(leaf, fixture: f, setup: setup)
        let before = try fingerprint(f)
        var library: ModelLibrary? = try await open(f, other)
        let state = await library!.snapshot()
        #expect(state.aceRecoveryModelIDs == [setup.id])
        #expect(state.aceFinalizationIssues.isEmpty)
        #expect(state.records.first { $0.id == setup.id }?.errorCode == "model.fileFailure.removeVerifiedFile")
        #expect(try fingerprint(f) == before)
        try await library!.shutdown(); library = nil

        #expect(chflags(leaf.path, 0) == 0)
        try updateFixtureIdentity(leaf, fixture: f, setup: setup)
        library = try await open(f, other)
        #expect(await library!.snapshot().aceRecoveryModelIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: prepared.path))
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        _ = try ModelDirectory(setup.installed).verifyRequired(f.entry.files)
        try await library!.shutdown()
    }

    @Test func cleanupRollbackLeavesAnOccupiedOriginalAddressUntouched() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.cleanupSave, fixture: f, other: other)
        let published = setup.installed.appendingPathComponent(ModelACEPreparation.directory)
        let holding = f.staging.appendingPathComponent("ace-retired-" + setup.id.description)
        let owned = try leafDigests(published)
        let unknown = published.appendingPathComponent("external-entry")
        let bytes = Data([1, 5, 9])
        let journal = try Data(contentsOf: setup.journal)
        var library: ModelLibrary? = try await open(f, other) { point in
            if point == "aceCleanup.beforeIndexRename" {
                try FileManager.default.createDirectory(at: published, withIntermediateDirectories: false)
                try bytes.write(to: unknown, options: .withoutOverwriting)
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let state = await library!.snapshot()
        #expect(state.aceRecoveryModelIDs == [setup.id])
        #expect(state.aceFinalizationIssues.isEmpty)
        #expect(try Data(contentsOf: unknown) == bytes)
        #expect(try leafDigests(holding) == owned)
        #expect(try Data(contentsOf: setup.journal) == journal)
        try await library!.shutdown(); library = nil

        // The test owns this synthetic interloper. Recovery never removes it.
        try FileManager.default.removeItem(at: published)
        library = try await open(f, other)
        #expect(await library!.snapshot().aceRecoveryModelIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: holding.path))
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        _ = try ModelDirectory(setup.installed).verifyRequired(f.entry.files)
        try await library!.shutdown()
    }

    @Test func attachmentIndexSyncFailureKeepsPublishedClosureAndJournal() async throws {
        let f = try ACEFileFixture(); defer { f.clean() }
        let other = try LibraryFixture(); defer { other.clean() }
        let setup = try await makePending(.attachmentSave, fixture: f, other: other)
        let oldStage = try f.pendingContent()
        let staged = try leafDigests(oldStage.url)
        let journal = try Data(contentsOf: setup.journal)
        var library: ModelLibrary? = try await open(f, other) { point in
            if point == "prepared.afterRename" || point == "aceStage.afterOwnerRemoval" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        let state = await library!.snapshot()
        #expect(state.aceRecoveryModelIDs.isEmpty)
        #expect(state.aceFinalizationIssues[setup.id]?.code == "model.failure.publishedStateSyncIncomplete")
        let prepared = setup.installed.appendingPathComponent(ModelACEPreparation.directory)
        #expect(try ModelDirectory(prepared).identity.sameNode(oldStage.identity))
        #expect(try leafDigests(prepared) == staged)
        #expect(try Data(contentsOf: setup.journal) == journal)
        let lease = try await library!.acquire(setup.id)
        #expect(try await library!.preparationIdentity(for: lease) == ModelACEPreparation.recipe)
        await library!.release(lease)
        #expect(try leafDigests(prepared) == staged)
        try await library!.shutdown(); library = nil

        library = try await open(f, other)
        #expect(await library!.snapshot().aceFinalizationIssues.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: setup.journal.path))
        #expect(try leafDigests(prepared) == staged)
        _ = try ModelDirectory(f.source).verifyRequired(f.entry.files)
        try await library!.shutdown()
    }

    private struct Pending {
        let id: ModelID
        let originalID: ModelID
        let healthyID: ModelID
        let installed: URL
        let journal: URL
    }
    private func open(_ fixture: ACEFileFixture, _ other: LibraryFixture,
                      checkpoint: @escaping @Sendable (String) throws -> Void = { _ in }) async throws -> ModelLibrary {
        try await ModelLibrary(stateDirectory: fixture.state, catalog: [fixture.entry, other.entry],
            acePreparation: { try fixture.prepare($0, $1) }, checkpoint: checkpoint)
    }
    private func makePending(_ fault: Fault, fixture f: ACEFileFixture, other: LibraryFixture) async throws -> Pending {
        let point = fault.cleanup ? "aceCleanup.beforeWrite" : fault == .attachmentPublished ? "prepared.afterRename" : "prepared.beforeWrite"
        let fail = Mutex(true)
        let library = try await open(f, other) { key in
            if key == point, fail.withLock({ value in let old = value; value = false; return old }) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        try await library.configureRoot(at: f.destination)
        let original = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
        let healthy = try await library.registerExisting(at: other.source, catalogID: other.entry.id)
        let proposal = try #require(await library.modelFilePreparation(for: f.request, entryToken: UUID()))
        if fault.cleanup {
            let lease = try await library.prepareModelFiles(proposal)
            await library.release(lease)
            await #expect(throws: (any Error).self) { try await library.clearRebuildableModelFiles(.init(rawValue: lease.modelID.rawValue)) }
        } else {
            await #expect(throws: (any Error).self) { _ = try await library.prepareModelFiles(proposal) }
        }
        let copy = try #require(await library.snapshot().records.first { $0.storage == .managed })
        let journal = f.state.appendingPathComponent(fault.cleanup ? "ace-cleanup.json" : "ace-attachment.json")
        #expect(FileManager.default.fileExists(atPath: journal.path))
        try await library.shutdown()
        return .init(id: copy.id, originalID: original, healthyID: healthy, installed: f.installations.appendingPathComponent(copy.id.description), journal: journal)
    }

    private func damage(_ fault: Fault, fixture f: ACEFileFixture, setup: Pending) throws -> () throws -> Void {
        let journal = setup.journal, original = try Data(contentsOf: journal)
        func replace(_ url: URL, with data: Data) throws -> () throws -> Void {
            let previous = try Data(contentsOf: url)
            try data.write(to: url)
            return { try previous.write(to: url) }
        }
        func addUnknown(_ directory: URL) throws -> () throws -> Void {
            let file = directory.appendingPathComponent("unknown.txt")
            try Data([9, 6, 3]).write(to: file)
            return { try FileManager.default.removeItem(at: file) }
        }
        func object(_ data: Data) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        func write(_ value: [String: Any], to url: URL) throws -> () throws -> Void {
            try replace(url, with: JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
        }
        func denyWrites(_ url: URL) throws -> () throws -> Void {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let permissions = try #require(attributes[.posixPermissions])
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: url.path)
            return { try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
        }
        let intentURL = f.state.appendingPathComponent("ace-preparation.json")
        var record = try object(original)
        switch fault {
        case .attachmentSave, .attachmentMove, .attachmentIndexRename, .cleanupSave, .cleanupIndexRename: return {}
        case .attachmentCorrupt, .cleanupCorrupt: return try replace(journal, with: Data("{broken".utf8))
        case .attachmentClosure, .attachmentPublished: return try addUnknown(setup.installed)
        case .attachmentPublishPermission, .cleanupRetirePermission: return try denyWrites(setup.installed)
        case .attachmentRetirePermission: return try denyWrites(f.staging)
        case .attachmentUnknownStage:
            return try addUnknown(f.pendingContent().url.deletingLastPathComponent())
        case .cleanupClosure:
            return try addUnknown(setup.installed.appendingPathComponent(ModelACEPreparation.directory))
        case .cleanupOccupiedSlot:
            let occupied = f.staging.appendingPathComponent("ace-retired-" + setup.id.description)
            try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
            _ = try addUnknown(occupied)
            return { try FileManager.default.removeItem(at: occupied) }
        case .attachmentMarker:
            return try replace(f.pendingContent().url.deletingLastPathComponent().appendingPathComponent("owner"), with: Data([9]))
        case .attachmentIntent:
            var intent = try object(Data(contentsOf: intentURL))
            intent["leaf"] = "ace-" + UUID().uuidString.lowercased()
            return try write(intent, to: intentURL)
        case .attachmentOwner, .attachmentSource, .attachmentOrphan, .attachmentSize:
            var stored = try #require(record["record"] as? [String: Any])
            var model = try #require(stored["record"] as? [String: Any])
            if fault == .attachmentOwner { model["catalogID"] = "invalid-owner" }
            if fault == .attachmentSize { model["totalBytes"] = 1 }
            if fault == .attachmentOrphan { model["id"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ModelID()), options: [.fragmentsAllowed]) }
            if fault == .attachmentSource { stored["verifiedRoot"] = try #require(record["stageRoot"]) }
            stored["record"] = model; record["record"] = stored
        case .attachmentStage:
            let stored = try #require(record["record"] as? [String: Any])
            record["stageRoot"] = try #require(stored["verifiedRoot"])
        case .attachmentUnsafeAddress: record["stage"] = "Installations/" + setup.id.description
        case .cleanupOwner, .cleanupOrphan:
            let id = fault == .cleanupOwner ? setup.originalID : ModelID()
            record["id"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(id), options: [.fragmentsAllowed])
        case .cleanupSource: record["root"] = try #require(record["derivedRoot"])
        case .cleanupDerived: record["derivedRoot"] = try #require(record["root"])
        }
        return try write(record, to: journal)
    }

    private func updateFixtureIdentity(_ file: URL, fixture f: ACEFileFixture, setup: Pending) throws {
        // chflags updates ctime. Keep both fixture ledgers consistent so the test
        // reaches deletion access preflight, rather than the identity mismatch guard.
        let leaf = file.lastPathComponent
        let identity = try ModelDirectory(file.deletingLastPathComponent()).fileIdentity(leaf)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(identity))
        func object(_ url: URL) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        }
        let indexURL = f.state.appendingPathComponent("index.json")
        var cleanup = try object(setup.journal)
        var derived = try #require(cleanup["derivedFiles"] as? [String: Any])
        derived[leaf] = encoded; cleanup["derivedFiles"] = derived
        try JSONSerialization.data(withJSONObject: cleanup, options: [.sortedKeys]).write(to: setup.journal)
        var index = try object(indexURL)
        var records = try #require(index["records"] as? [[String: Any]])
        let recordIndex = try #require(records.indices.first { index in
            guard let model = records[index]["record"], let data = try? JSONSerialization.data(withJSONObject: model),
                  let decoded = try? JSONDecoder().decode(ModelRecord.self, from: data) else { return false }
            return decoded.id == setup.id
        })
        var files = try #require(records[recordIndex]["verifiedFiles"] as? [String: Any])
        files[ModelACEPreparation.directory + "/" + leaf] = encoded
        records[recordIndex]["verifiedFiles"] = files; index["records"] = records
        try JSONSerialization.data(withJSONObject: index, options: [.sortedKeys]).write(to: indexURL)
    }

    private func leafDigests(_ root: URL) throws -> [String: String] {
        let directory = try ModelDirectory(root)
        return try Dictionary(uniqueKeysWithValues: directory.entries().keys.map { ($0, ACEFileFixture.digest(try directory.read($0))) })
    }

    private func fingerprint(_ f: ACEFileFixture, only: [URL]? = nil) throws -> [String: String] {
        var result: [String: String] = [:]
        for root in only ?? [f.source, f.destination] {
            let tree = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]))
            for case let url as URL in tree {
                result[url.path] = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                    ? "directory" : ACEFileFixture.digest(Data(contentsOf: url))
            }
        }
        if only == nil {
            for name in try FileManager.default.contentsOfDirectory(atPath: f.state.path) where name.hasPrefix("ace-") {
                let url = f.state.appendingPathComponent(name)
                result[url.path] = try ACEFileFixture.digest(Data(contentsOf: url))
            }
        }
        return result
    }

    private func expectBlock(_ code: String, cause: String, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            Issue.record("Expected ACE recovery to block this operation")
        } catch {
            let issue = WorkflowIssue.presentation(for: error)
            #expect(issue?.code == code)
            #expect(issue?.arguments?["causeCode"] == cause)
        }
    }

    private func expectHealthyModelRuns(_ id: ModelID, in library: ModelLibrary) async throws {
        let base = ACERecoveryInferenceFixture(library: library, id: id)
        let reference = try await library.resolve(id)
        let request = InferenceRequest(model: reference, input: .image(.init(prompt: "fixture", width: 512, height: 512, steps: 1, guidanceScale: 1, seed: 1)))
        let engine = ModelLibraryInferenceEngine(base: base, library: library)
        let run = try await engine.submit(request, backendID: "fixture")
        #expect(await run.outcome() == .completed(.init(metadata: ["fixture": "complete"])))
        #expect(await base.submissions == [reference])
        #expect(await base.observedLeaseCounts == [1])
        #expect(await library.snapshot().records.first { $0.id == id }?.activeLeaseCount == 0)
    }
}

private actor ACERecoveryInferenceFixture: InferenceEngine {
    let library: ModelLibrary
    let id: ModelID
    var submissions: [ModelReference] = []
    var observedLeaseCounts: [Int] = []
    init(library: ModelLibrary, id: ModelID) { self.library = library; self.id = id }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions.append(request.model)
        let snapshot = await library.snapshot()
        observedLeaseCounts.append(snapshot.records.first { $0.id == id }?.activeLeaseCount ?? 0)
        return .init(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {},
            outcome: { .completed(.init(metadata: ["fixture": "complete"])) })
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
