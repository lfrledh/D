import DTestSupport
import DInference
import Darwin
import Foundation
import Testing
import Synchronization
@testable import DWorkbench

@Suite(.serialized)
struct ModelVideoPreparationTests {
    @Test(.timeLimit(.minutes(120)),
          .enabled(if: ProcessInfo.processInfo.environment["D_TEST_LTX25_RAW"] != nil))
    func fixedLTX25OriginalResourcesUseProductionPreparation() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = URL(fileURLWithPath: try #require(env["D_TEST_LTX25_RAW"]))
        let root = URL(fileURLWithPath: try #require(env["D_TEST_LTX25_PREPARE_ROOT"]))
        let state = root.appendingPathComponent("state"), destination = root.appendingPathComponent("prepared")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let expected = try #require(ModelCatalog.entries().first { $0.id == "ltx-2.5-bf16" })
        let directory = try ModelDirectory(source), before = try directory.entries()
        let start = Date(), library = try await ModelLibrary(stateDirectory: state, catalog: [expected])
        do {
            let id = try await library.registerExisting(at: source, catalogID: expected.id)
            #expect(await library.snapshot().records.first?.state == .preparationRequired)
            let output = try await library.prepareVideo(id, in: destination)
            let target = try ModelDirectory(output)
            let manifest = try #require(JSONSerialization.jsonObject(with: target.read("D-VIDEO-PACK.json")) as? [String: Any])
            #expect(manifest["profile"] as? String == "ltx-2.5-dev-bf16-full-v1")
            #expect(manifest["modelRevision"] as? String == expected.revision)
            #expect(Set(manifest.keys) == ["schemaVersion", "profile", "modelRevision"])
            #expect(try directory.entries() == before)
            #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
            for file in expected.files {
                #expect(try !target.fileIdentity("model/" + file.path).sameNode(directory.fileIdentity(file.path)))
            }
            try JSONSerialization.data(withJSONObject: ["prepared": output.path, "modelRevision": expected.revision,
                "fileCount": expected.files.count, "seconds": Date().timeIntervalSince(start),
                "sourceUnchanged": true, "activeLeaseCount": 0, "guiVerified": false], options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent("result.json"), options: .withoutOverwriting)
            try await library.shutdown()
        } catch { try? await library.shutdown(); throw error }
    }

    private func entry(_ fixture: LibraryFixture) -> ModelCatalogEntry {
        .init(id: "minimax-h3-fl2va-bf16", title: "H3 controlled fixture", repository: "fixture/model",
            revision: "42ed227ee7df40d41602854ae760620d6eb651fe", files: fixture.entry.files,
            workflowProfileID: "d.video.minimax-h3-fl2va-bf16-full-v1", preparation: .required).testInventory()
    }
    @Test func preparesIndependentExactBytesAndKeepsRawInstallationNonExecutable() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [entry(fixture)])
        let id = try await library.registerExisting(at: fixture.source, catalogID: entry(fixture).id)
        #expect(try await library.canPrepareVideo(id))
        await #expect(throws: (any Error).self) { try await library.acquire(id) }
        let source = try ModelDirectory(fixture.source), before = try source.entries()
        let prepared = try await library.prepareVideo(id, in: fixture.destination)
        let target = try ModelDirectory(prepared)
        for (path, bytes) in fixture.contents {
            #expect(try target.read("model/" + path) == bytes)
            #expect(try !target.fileIdentity("model/" + path).sameNode(source.fileIdentity(path)))
        }
        let manifest = try #require(JSONSerialization.jsonObject(with: target.read("D-VIDEO-PACK.json")) as? [String: Any])
        #expect(manifest["profile"] as? String == "minimax-h3-fl2va-bf16-full-v1")
        #expect(manifest["modelRevision"] as? String == entry(fixture).revision)
        #expect(try source.entries() == before)
        let record = try #require(await library.snapshot().records.first)
        #expect(record.state == .preparationRequired && record.activeLeaseCount == 0)
        await #expect(throws: (any Error).self) { try await library.acquire(id) }
        try await library.remove(id) // external registration only: prepared copy must survive.
        #expect(try target.read("model/config.json") == fixture.contents["config.json"])
        try await library.shutdown()
    }
    @Test func cancelledCopyIsNotPublishedAndNeverOverwritesOrFollowsLinks() throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        let before = try source.entries()
        #expect(throws: CancellationError.self) {
            try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "cancelled") { index in
                if index == 1 { throw CancellationError() }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("cancelled").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(try source.entries() == before)
        let completed = try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "complete")
        let completeBefore = try ModelDirectory(completed).entries()
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "complete")
        }
        #expect(try ModelDirectory(completed).entries() == completeBefore)
        try FileManager.default.createSymbolicLink(at: fixture.destination.appendingPathComponent("alias"), withDestinationURL: fixture.source)
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "alias")
        }
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: try source.child("weights"), name: "inside")
        }
    }
    @Test(arguments: ["intent-error", "rename-conflict", "late-cancel"])
    func completedPackSurvivesPublicationInterruption(kind: String) throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        let expected = entry(fixture), name = "completed"
        let journal = fixture.root.appendingPathComponent("test-publication-intent.json")
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: expected, parent: parent, name: name,
                beforePublish: { stage, files in
                    let record: [String: Any] = ["path": stage.url.path, "inode": stage.identity.inode,
                                                "count": files.count]
                    try JSONSerialization.data(withJSONObject: record).write(to: journal, options: .withoutOverwriting)
                    if kind == "rename-conflict" {
                        try FileManager.default.createDirectory(at: fixture.destination.appendingPathComponent(name), withIntermediateDirectories: false)
                    } else if kind == "late-cancel" { throw CancellationError() }
                    else { throw ModelLibraryError.storage("Fixture publication intent written") }
                })
        }
        let record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        let url = URL(fileURLWithPath: try #require(record["path"] as? String))
        let retained = try ModelDirectory(url)
        #expect(retained.identity.inode == (record["inode"] as? NSNumber)?.uint64Value)
        #expect(try retained.verify(ModelVideoPreparation.requiredFiles(in: retained, entry: expected)).count == expected.files.count + 1)
        #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("D-VIDEO-PACK.json").path))
    }

    @Test func publicationSnapshotCannotRebindReplacedBytes() throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let folder = try ModelDirectory(f.source), pinned = try folder.entries()
        #expect(try folder.publicationTree(matching: pinned).files == pinned)
        let path = f.source.appendingPathComponent("config.json")
        try Data(contentsOf: path).write(to: path, options: .atomic)
        #expect(throws: ModelLibraryError.self) { try folder.publicationTree(matching: pinned) }
    }

    @Test func originalReplacedDuringIntentCancelsPublication() throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let source = try ModelDirectory(f.source), parent = try ModelDirectory(f.destination)
        let raw = entry(f), output = f.destination.appendingPathComponent("reserved")
        let path = f.source.appendingPathComponent("config.json")
        #expect(throws: ModelLibraryError.self) {
            try ModelVideoPreparation.prepare(source: source, entry: raw, parent: parent, name: output.lastPathComponent,
                beforePublish: { _, _ in try Data("new original".utf8).write(to: path, options: .atomic) })
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: path) == Data("new original".utf8))
    }

    @Test(arguments: ["replace-stage", "replace-file"])
    func intentRaceNeverPublishesSubstitutedFiles(change: String) throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        let before = try source.entries(), name = "never-publish"
        let copy = fixture.root.appendingPathComponent("held-aside")
        let changed = change == "replace-stage" ? "marker" : "model/config.json"
        let original = entry(fixture)
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: original, parent: parent, name: name,
                beforePublish: { stage, _ in
                    if change == "replace-stage" {
                        try FileManager.default.moveItem(at: stage.url, to: copy)
                        try FileManager.default.createDirectory(at: stage.url, withIntermediateDirectories: false)
                    }
                    try Data("replacement".utf8).write(to: stage.url.appendingPathComponent(changed), options: .atomic)
                })
        }
        #expect(try source.entries() == before)
        let children = try FileManager.default.contentsOfDirectory(at: parent.url, includingPropertiesForKeys: nil)
        let retained = try #require(children.first)
        #expect(children.count == 1)
        #expect(retained.lastPathComponent.hasPrefix(".d-video-preparing-"))
        #expect(!FileManager.default.fileExists(atPath: parent.url.appendingPathComponent(name).path))
        #expect(try Data(contentsOf: retained.appendingPathComponent(changed)) == Data("replacement".utf8))
    }

    @Test(arguments: ["unknown-neighbor", "changed-owned-file"])
    func cancelledPreparationRetainsUnownedOrChangedStage(kind: String) throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        #expect(throws: CancellationError.self) {
            try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "unused") { index in
                guard index == 1 else { return }
                let stage = try #require(FileManager.default.contentsOfDirectory(at: fixture.destination, includingPropertiesForKeys: nil).first)
                let target = kind == "unknown-neighbor" ? stage.appendingPathComponent("personal.txt") :
                    stage.appendingPathComponent("model/" + entry(fixture).files[0].path)
                try Data("do not delete".utf8).write(to: target)
                throw CancellationError()
            }
        }
        let retained = try #require(FileManager.default.contentsOfDirectory(at: fixture.destination, includingPropertiesForKeys: nil).first)
        #expect(retained.lastPathComponent.hasPrefix(".d-video-preparing-"))
        let target = kind == "unknown-neighbor" ? retained.appendingPathComponent("personal.txt") :
            retained.appendingPathComponent("model/" + entry(fixture).files[0].path)
        #expect(try Data(contentsOf: target) == Data("do not delete".utf8))
    }

    @Test(arguments: ["readme", "cache", "link"])
    func fixedVideoSourceIgnoresUnrelatedEntries(kind: String) throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let extra = fixture.source.appendingPathComponent(kind)
        switch kind {
        case "readme": try Data("unrelated".utf8).write(to: extra)
        case "cache": try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        default: try FileManager.default.createSymbolicLink(at: extra,
            withDestinationURL: fixture.root.appendingPathComponent("missing-extra"))
        }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        let before = try source.verifyRequired(entry(fixture).files)
        let output = try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "with-extra")
        let target = try ModelDirectory(output)
        #expect(try source.requiredTree(paths: Set(entry(fixture).files.map(\.path))) == before)
        for (path, bytes) in fixture.contents { #expect(try target.read("model/" + path) == bytes) }
        var info = stat()
        #expect(lstat(extra.path, &info) == 0)
        #expect(try target.entries().keys.sorted() == (fixture.contents.keys.map { "model/" + $0 } + ["D-VIDEO-PACK.json"]).sorted())
    }
    @Test(arguments: ["missing", "changed", "leaf-link", "parent-link"])
    func fixedVideoSourceRejectsChangedRequiredPaths(kind: String) throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let leaf = fixture.source.appendingPathComponent("weights/payload.bin")
        switch kind {
        case "missing": try FileManager.default.removeItem(at: leaf)
        case "changed": try Data(repeating: 0, count: fixture.contents["weights/payload.bin"]!.count).write(to: leaf)
        case "leaf-link":
            try FileManager.default.removeItem(at: leaf)
            try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: fixture.root.appendingPathComponent("missing"))
        default:
            let parent = fixture.source.appendingPathComponent("weights")
            let moved = fixture.root.appendingPathComponent("moved-weights")
            try FileManager.default.moveItem(at: parent, to: moved)
            try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "invalid")
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("invalid").path))
    }
    @Test func sourceChangeDuringFixedVideoPreparationCannotPublish() throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        let expected = entry(fixture)
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: expected, parent: parent, name: "source-changed") { index in
                if index == expected.files.count {
                    try Data(repeating: 0, count: fixture.contents["weights/payload.bin"]!.count)
                        .write(to: fixture.source.appendingPathComponent("weights/payload.bin"))
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("source-changed").path))
    }
    @Test func damagedBytesAndUnconvertedRecipeCannotBecomeReadyPack() throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        try Data("not the original".utf8).write(to: fixture.source.appendingPathComponent("config.json"))
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: entry(fixture), parent: parent, name: "damaged")
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("damaged").path))
        #expect(ModelVideoPreparation.profile(for: fixture.entry) == nil)
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: fixture.entry, parent: parent, name: "unconverted")
        }
    }
    @Test func postVerificationTamperIsNotPublished() throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let source = try ModelDirectory(fixture.source), parent = try ModelDirectory(fixture.destination)
        let expected = entry(fixture)
        #expect(throws: (any Error).self) {
            try ModelVideoPreparation.prepare(source: source, entry: expected, parent: parent, name: "tampered") { index in
                if index == expected.files.count {
                    let stage = try #require(FileManager.default.contentsOfDirectory(at: fixture.destination, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".d-video-preparing-") })
                    try Data(repeating: 0, count: fixture.contents["config.json"]!.count).write(to: stage.appendingPathComponent("model/config.json"))
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("tampered").path))
    }
    @Test func shutdownCancelsAndDrainsPreparationBeforeReleasingItsLease() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [entry(fixture)])
        let id = try await library.registerExisting(at: fixture.source, catalogID: entry(fixture).id)
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let preparing = Task {
            defer { signal.finish() }
            return try await library.prepareVideo(id, in: fixture.destination) { index in
                if index == 0 {
                    signal.yield(())
                    let deadline = Date().addingTimeInterval(5)
                    while !Task.isCancelled && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                    try Task.checkCancellation()
                    throw ModelLibraryError.storage("Fixture expected shutdown cancellation within five seconds")
                }
            }
        }
        var iterator = entered.makeAsyncIterator()
        let observed = await iterator.next()
        #expect(observed != nil)
        try await library.shutdown()
        await #expect(throws: CancellationError.self) { try await preparing.value }
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).allSatisfy { $0.hasPrefix(".d-video-preparing-") })
    }

}


extension ModelVideoPreparationTests {
    @Test func externalVideoPackCountsOnceWithoutGrantingDeletion() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = entry(f)
        let catalog = ModelCatalogEntry(id: raw.id, title: raw.title, repository: raw.repository, revision: raw.revision,
            files: raw.files, workflowProfileID: raw.workflowProfileID, workflowIdentity: "video:fixture-execution", preparation: .required).testInventory()
        let pack = try ModelVideoPreparation.prepare(source: ModelDirectory(f.source), entry: catalog,
            parent: ModelDirectory(f.destination), name: "standalone")
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [catalog])
        let validate: @Sendable (URL) async throws -> ModelReference = { .init(directory: $0, revision: "fixture-execution") }
        let selection = try await library.inspectLocalFiles(at: pack, catalogID: catalog.id, validatePrepared: validate)
        let id = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: validate)
        #expect(try await library.registerLocalFiles(selection, storage: .external, validatePrepared: validate) == id)
        let status = await library.storageStatus(defaultRoot: f.root)
        #expect(status.external.map(\.id) == [id] && status.foreign.isEmpty)
        await #expect(throws: ModelLibraryError.self) { try await library.deleteOwnedCopy(.init(rawValue: id.rawValue)) }
        #expect(try ModelDirectory(pack).read("model/config.json") == f.contents["config.json"])
        try await library.shutdown()
    }

    @Test func localFileModesPrepareOneFinalCopyAndKeepOriginalReadOnly() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let raw = entry(fixture)
        let entry = ModelCatalogEntry(id: raw.id, title: raw.title, repository: raw.repository, revision: raw.revision,
            files: raw.files, workflowProfileID: raw.workflowProfileID, workflowIdentity: "video:fixture-execution", preparation: .required).testInventory()
        var library: ModelLibrary? = try await ModelLibrary(stateDirectory: fixture.state, catalog: [entry])
        try await library!.configureRoot(at: fixture.destination)
        let source = try ModelDirectory(fixture.source), before = try source.entries()
        let validate: @Sendable (URL) async throws -> ModelReference = { url in .init(directory: url, revision: "fixture-execution") }
        let selection = try await library!.inspectLocalFiles(at: fixture.source, catalogID: entry.id, validatePrepared: validate)
        #expect(!selection.supportsOriginal && !selection.prepared)
        let beforeSpace = try #require(await library!.localFileSpace(selection))
        #expect(beforeSpace.retainedBytes == beforeSpace.additionalBytes)
        #expect(beforeSpace.additionalBytes > entry.totalBytes && beforeSpace.additionalBytes < entry.totalBytes + 65_536)
        await #expect(throws: (any Error).self) { _ = try await library!.registerLocalFiles(selection, storage: .external, validatePrepared: validate) }
        let copy = try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: validate)
        let resources = await library!.snapshot().resources
        #expect(resources.filter { $0.record.storage == .managed }.count == 1)
        #expect(resources.first { $0.record.id == copy }?.control.role == .execution)
        let output = try await library!.resolve(copy).directory
        #expect(try source.entries() == before)
        #expect(try await library!.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) == copy)
        try await library!.reverifyResource(.init(rawValue: copy.rawValue), preparedValidator: validate)
        #expect(try await library!.resolve(copy).directory == output)
        // Managed files may never be aliased under a second external owner.
        let managed = try await library!.inspectLocalFiles(at: output, catalogID: entry.id, validatePrepared: validate)
        await #expect(throws: (any Error).self) { _ = try await library!.registerLocalFiles(managed, storage: .external, validatePrepared: validate) }
        try await library!.shutdown(); library = nil
        try FileManager.default.moveItem(at: fixture.source, to: fixture.root.appendingPathComponent("isolated-source"))
        let cold = try await ModelLibrary(stateDirectory: fixture.state, catalog: [entry])
        #expect(try await cold.resolve(copy).directory == output)
        #expect(try ModelDirectory(output).verify(ModelVideoPreparation.requiredFiles(in: ModelDirectory(output), entry: entry)).count == entry.files.count + 1)
        try await cold.deleteOwnedCopy(.init(rawValue: copy.rawValue))
        #expect(!FileManager.default.fileExists(atPath: output.path))
        try await cold.shutdown()
    }

    @Test func preparedMarkerWithoutWeightsNeverRegisters() async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let raw = entry(fixture)
        let entry = ModelCatalogEntry(id: raw.id, title: raw.title, repository: raw.repository, revision: raw.revision,
            files: raw.files, workflowProfileID: raw.workflowProfileID, workflowIdentity: "video:fixture-execution", preparation: .required).testInventory()
        let fake = fixture.root.appendingPathComponent("incomplete")
        try FileManager.default.createDirectory(at: fake.appendingPathComponent("model"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "profile": "minimax-h3-fl2va-bf16-full-v1", "modelRevision": entry.revision]).write(to: fake.appendingPathComponent("D-VIDEO-PACK.json"))
        let library = try await ModelLibrary(stateDirectory: fixture.state, catalog: [entry])
        let validate: @Sendable (URL) async throws -> ModelReference = { .init(directory: $0, revision: "fixture-execution") }
        let selection = try await library.inspectLocalFiles(at: fake, catalogID: entry.id, validatePrepared: validate)
        await #expect(throws: (any Error).self) { _ = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: validate) }
        #expect(await library.snapshot().records.isEmpty)
        try await library.shutdown()
    }
}

extension ModelVideoPreparationTests {
    @Test(.timeLimit(.minutes(1)), arguments: ["cancel", "save"])
    func interruptedPreparedCopyKeepsExactCompleteChildAndColdRetry(kind: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let profile = ExternalVideoExecutionProfile.ltx23BF16Full
        let pack = f.root.appendingPathComponent("prepared-local")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        var files = [ModelFile]()
        for prefix in ["model", "text_encoder"] {
            for file in f.entry.files {
                let path = prefix + "/" + file.path, target = pack.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try f.contents[file.path]!.write(to: target)
                files.append(.init(path: path, size: file.size, sha256: file.sha256))
            }
        }
        try JSONEncoder().encode(ExternalVideoModelManifest(profile: profile)).write(to: pack.appendingPathComponent(ExternalVideoModelManifest.filename))
        let entry = ModelCatalogEntry(id: "local-" + profile.rawValue, title: "Controlled LTX closure fixture", repository: "fixture/local",
            revision: profile.modelRevision, files: files, workflowProfileID: "d.video." + profile.rawValue,
            workflowIdentity: "video:" + profile.modelIdentity, preparation: .required, localPreparedOnly: true).testInventory()
        let validate: @Sendable (URL) async throws -> ModelReference = { url in
            let marker = try JSONDecoder().decode(ExternalVideoModelManifest.self, from: Data(contentsOf: url.appendingPathComponent(ExternalVideoModelManifest.filename)))
            try marker.validate()
            return .init(directory: url, revision: marker.profile.modelIdentity)
        }
        let original = try ModelDirectory(pack).entries()
        let failRegistration = Mutex(false), failedWrites = Mutex(0)
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [entry, f.entry], checkpoint: { point in
            if point == "registration.beforeWrite", failRegistration.withLock({ $0 }) {
                failedWrites.withLock { $0 += 1 }
                throw ModelLibraryError.storage("isolated prepared-copy registration write failure")
            }
        })
        try await owner!.configureRoot(at: f.destination)
        let choices = try await owner!.inspectLocalCandidates(at: pack, validatePrepared: validate)
        let (entered, enter) = AsyncStream<Void>.makeStream(), calls = Mutex(0)
        let request = Task { [owner = owner!] in
            try await owner.registerLocalFiles(choices[0], storage: .managed) { url in
                let count = calls.withLock { $0 += 1; return $0 }
                if count == 2 {
                    enter.yield(()); enter.finish()
                    if kind == "cancel" { try await waitForTestCancellation(within: .seconds(30)) }
                    else { failRegistration.withLock { $0 = true } }
                }
                return try await validate(url)
            }
        }
        for await _ in entered { break }
        if kind == "cancel" {
            request.cancel()
            await #expect(throws: CancellationError.self) { try await request.value }
        } else {
            await #expect(throws: (any Error).self) { try await request.value }
            #expect(failedWrites.withLock { $0 } == 1)
        }
        let copies = await owner!.snapshot().resources.filter { $0.record.storage == .managed }
        let copy = try #require(copies.first)
        #expect(copies.count == 1 && copy.record.registrationState == .unregistered && copy.record.activeLeaseCount == 0)
        let output = try #require(copy.record.directory)
        #expect(try ModelDirectory(output).verifyRequired(files).files.count == files.count)
        #expect(try ModelDirectory(pack).entries() == original)
        let completedFiles = try ModelDirectory(output).entries()
        try await owner!.shutdown(); owner = nil
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [entry, f.entry])
        let retry = try await cold.registerLocalFiles(choices[0], storage: .managed, validatePrepared: validate)
        #expect(retry == copy.record.id)
        let recovered = await cold.snapshot().resources.filter { $0.record.storage == .managed }
        #expect(recovered.count == 1 && recovered.first?.record.registrationState == .registered)
        #expect(try ModelDirectory(output).entries() == completedFiles)
        #expect(try ModelDirectory(pack).entries() == original)
        try await cold.shutdown()
    }

    @Test(arguments: [false, true]) func compatiblePreparedCopyClosesEncoderAndSurvivesSourceRemovalAndColdOpen(queuedDownload: Bool) async throws {
        let f = try LibraryFixture(large: queuedDownload); defer { f.clean() }
        let server = try await LoopbackServer(f, mode: "gate")
        let profile = ExternalVideoExecutionProfile.ltx23BF16Full
        let pack = f.root.appendingPathComponent("prepared-local")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        var files = [ModelFile]()
        for prefix in ["model", "text_encoder"] {
            for file in f.entry.files {
                let path = prefix + "/" + file.path, target = pack.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try f.contents[file.path]!.write(to: target)
                files.append(.init(path: path, size: file.size, sha256: file.sha256))
            }
        }
        try JSONEncoder().encode(ExternalVideoModelManifest(profile: profile)).write(to: pack.appendingPathComponent(ExternalVideoModelManifest.filename))
        let entry = ModelCatalogEntry(id: "local-" + profile.rawValue, title: "Controlled LTX closure fixture", repository: "fixture/local",
            revision: profile.modelRevision, files: files, workflowProfileID: "d.video." + profile.rawValue,
            workflowIdentity: "video:" + profile.modelIdentity, preparation: .required, localPreparedOnly: true).testInventory()
        let validate: @Sendable (URL) async throws -> ModelReference = { url in
            let marker = try JSONDecoder().decode(ExternalVideoModelManifest.self, from: Data(contentsOf: url.appendingPathComponent(ExternalVideoModelManifest.filename)))
            try marker.validate()
            return .init(directory: url, revision: marker.profile.modelIdentity)
        }
        let before = try ModelDirectory(pack).entries()
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [entry, f.entry],
            transport: URLSessionModelRangeTransport(allowsLocalHTTP: true), sourceBaseURL: server.url)
        try await owner!.configureRoot(at: f.destination)
        await #expect(throws: ModelLibraryError.self) { _ = try await owner!.enqueueDownloads([entry.id], postAction: .register) }
        let choices = try await owner!.inspectLocalCandidates(at: pack, validatePrepared: validate)
        #expect(choices.count == 1 && choices[0].supportsOriginal)
        let id: ModelID
        do {
            let (entered, enter) = AsyncStream<Void>.makeStream(), (resumed, resume) = AsyncStream<Void>.makeStream()
            let firstValidation = Mutex(true), library = owner!
            defer { resume.finish() }
            let request = Task {
                try await library.registerLocalFiles(choices[0], storage: .managed) { url in
                    if queuedDownload, firstValidation.withLock({ value in let old = value; value = false; return old }) {
                        enter.yield(()); enter.finish()
                        for await _ in resumed { break }
                    }
                    return try await validate(url)
                }
            }
            var download: ModelDownloadTask?
            if queuedDownload {
                for await _ in entered { break }
                download = try await library.enqueueDownloads([f.entry.id], postAction: .filesOnly).first
                #expect(await library.snapshot().downloads.first?.state == .queued)
                resume.yield(()); resume.finish()
            }
            do { id = try await request.value }
            catch { try server.setMode("valid"); try? await library.shutdown(); throw error }
            if let download {
                try server.setMode("valid")
                _ = try await waitRecord(library, id: download.resourceID.modelID, matching: { $0.state == .installed })
            }
        } // Release this task's library reference before the independent cold instance.
        let snapshot = await owner!.snapshot()
        let copy = try #require(snapshot.records.first { $0.id == id }?.directory)
        #expect(await owner!.storageStatus().external.isEmpty)
        #expect(snapshot.uniqueRunnableResource(identity: entry.workflowIdentity!)?.record.id == id)
        #expect(try ModelDirectory(pack).entries() == before)
        #expect(try ModelDirectory(copy).entries().count == files.count + 1)
        try await owner!.shutdown(); owner = nil
        // Disconnect the exact fixture source without modifying its contents.
        try FileManager.default.moveItem(at: pack, to: f.root.appendingPathComponent("source-disconnected"))
        let reopened = try await ModelLibrary(stateDirectory: f.state, catalog: [entry, f.entry])
        try await reopened.reverifyResource(.init(rawValue: id.rawValue), preparedValidator: validate)
        #expect(await reopened.snapshot().uniqueRunnableResource(identity: entry.workflowIdentity!)?.record.id == id)
        #expect(try ModelDirectory(copy).verifyRequired(files).files.count == files.count)
        #expect(await reopened.snapshot().downloads.count == (queuedDownload ? 1 : 0))
        try await reopened.shutdown()
    }
}

extension ModelVideoPreparationTests {
    @Test func localRecipeResourcesAreExactAndDoNotBecomeDownloads() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let entries = try ModelCatalog.entries().filter(\.localPreparedOnly)
        for (index, names) in [["ltx23-bf16", "gemma3-bf16"], ["ltx23-q8-test", "gemma3-q4-test"]].enumerated() {
            var expected = [ModelFile]()
            for (prefix, name) in zip(["model", "text_encoder"], names) {
                let data = try Data(contentsOf: repo.appendingPathComponent("Backends/Video/Adapters/Resources/" + name + ".json"))
                let value = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                for file in try #require(value["files"] as? [[String: Any]]) {
                    expected.append(.init(path: prefix + "/" + (file["name"] as! String), size: (file["size"] as! NSNumber).uint64Value, sha256: file["sha256"] as! String))
                }
            }
            #expect(entries[index].files == expected)
        }
        #expect(entries.count == 2 && entries.allSatisfy(\.localPreparedOnly))
        #expect(entries.map { $0.files.count } == [28, 26]) // marker is separately validated and captured
        #expect(entries.allSatisfy { $0.files.contains { $0.path == "text_encoder/tokenizer.json" } && $0.files.contains { $0.path == "text_encoder/tokenizer.model" } })
        #expect(entries[0].workflowIdentity != entries[1].workflowIdentity)
        let frozen = try FrozenModelCatalog.entries()
        let release = frozen.filter { entry in !CompiledTextRegistration.all.contains { $0.id == entry.id } }
        #expect(release.filter { !$0.localPreparedOnly }.count == 18)
        let catalog = try ModelCatalog.entries()
        // A previously download-only row can now have an executable declaration.
        // Compare its entire original acquisition contract, and require that the
        // only added fields are the exact registered task and workflow identity.
        for original in release {
            let matches = catalog.filter { $0.id == original.id }
            try #require(matches.count == 1)
            let actual = try #require(matches.first)
            if original.workflowProfileID == nil, original.workflowIdentity == nil, original.imageProfile == nil,
               let declared = original.installationDeclaration, declared.offered, declared.commandOnly != true {
                let task = try #require(declared.tasks.first)
                let expected = DeclaredModel(model: declared, schema: task)
                #expect(actual.workflowProfileID == expected.id)
                #expect(actual.workflowIdentity == expected.identity)
                #expect(actual.installationDeclaration == declared)
                #expect(actual == ModelCatalogEntry(id: original.id, title: original.title,
                    repository: original.repository, revision: original.revision, files: original.files,
                    workflowProfileID: expected.id, workflowIdentity: expected.identity, preparation: original.preparation,
                    modelSpec: original.modelSpec, memoryGuidance: original.memoryGuidance,
                    provenance: original.provenance, acquisitionDisclosure: original.acquisitionDisclosure,
                    localPreparedOnly: original.localPreparedOnly))
            } else {
                #expect(actual == original)
            }
        }
        let extras = DeclaredModel.supplied.filter { spec in spec.commandOnly != true && !frozen.contains { $0.id == spec.id } }
        for offline in DeclaredModel.supplied where offline.commandOnly == true {
            #expect(!catalog.contains { $0.id == offline.id } && offline.allowsCommand && !offline.offered)
        }
        #expect(catalog.filter { !$0.localPreparedOnly }.count == 18 + CompiledTextRegistration.all.count + extras.count)
        #expect(Set(catalog.map(\.id)) == Set(frozen.map(\.id) + extras.map(\.id)))
    }

    @Test func copyAdditionDoesNotReenableAnExplicitlyRemovedSource() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [f.entry])
        try await library.configureRoot(at: f.destination)
        let selection = try await library.inspectLocalCandidates(at: f.source, validatePrepared: nil)[0]
        let original = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil)
        try await library.unregister(original)
        let copy = try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        let snapshot = await library.snapshot()
        #expect(snapshot.records.first { $0.id == original }?.registrationState == .unregistered)
        #expect(snapshot.records.first { $0.id == copy }?.registrationState == .registered)
        #expect(snapshot.downloads.isEmpty)
        await #expect(throws: ModelLibraryError.self) { _ = try await library.inspectLocalCandidates(at: f.source, catalogID: f.entry.id, revision: "wrong", validatePrepared: nil) }
        try await library.shutdown()
    }
}


extension ModelVideoPreparationTests {
    @Test(.timeLimit(.minutes(1))) func shutdownDrainsWholeLocalAdditionBeforeReleasingLocations() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = entry(f), validationExited = Mutex(false)
        let owner = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        try await owner.configureRoot(at: f.destination)
        let selection = try await owner.inspectLocalFiles(at: f.source, catalogID: raw.id, validatePrepared: nil)
        let original = try ModelDirectory(f.source).entries()
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let request = Task {
            try await owner.registerLocalFiles(selection, storage: .managed) { url in
                defer { validationExited.withLock { $0 = true } }
                enter.yield(()); enter.finish()
                try await waitForTestCancellation(within: .seconds(30))
                return .init(directory: url, revision: "fixture-execution")
            }
        }
        for await _ in entered { break }
        try await owner.shutdown()
        #expect(validationExited.withLock { $0 })
        await #expect(throws: CancellationError.self) { try await request.value }
        let state = await owner.snapshot()
        #expect(state.records.allSatisfy { $0.activeLeaseCount == 0 })
        let child = try #require(state.resources.first { $0.control.role == .execution })
        #expect(child.record.registrationState == .unregistered)
        #expect(FileManager.default.fileExists(atPath: try #require(child.record.directory).path))
        #expect(try ModelDirectory(f.source).entries() == original)
        await #expect(throws: (any Error).self) { try await owner.registerLocalFiles(selection, storage: .external, validatePrepared: nil) }
    }

    @Test(arguments: ["validation", "save"])
    func localManagedAdditionFailureRetriesExactChildAfterColdOpen(kind: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = entry(f), fault = Mutex(false)
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], checkpoint: { point in
            if point == "registration.beforeWrite", fault.withLock({ $0 }) {
                throw ModelLibraryError.storage("isolated managed registration write failure")
            }
        })
        try await owner!.configureRoot(at: f.destination)
        let source = try await owner!.registerExisting(at: f.source, catalogID: raw.id)
        let selection = try await owner!.inspectLocalFiles(at: f.source, catalogID: raw.id, validatePrepared: nil)
        let original = try ModelDirectory(f.source).entries()
        fault.withLock { $0 = kind == "save" }
        await #expect(throws: (any Error).self) {
            try await owner!.registerLocalFiles(selection, storage: .managed) { url in
                if kind == "validation" { throw ModelLibraryError.integrity("isolated adapter validation failure") }
                return .init(directory: url, revision: "fixture-execution")
            }
        }
        let child = try #require(await owner!.snapshot().resources.first { $0.control.parentResourceID?.modelID == source })
        let output = try #require(child.record.directory), files = try ModelDirectory(output).entries()
        #expect(child.record.storage == .managed && child.record.registrationState == .unregistered)
        #expect(await owner!.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        fault.withLock { $0 = false }
        try await owner!.shutdown(); owner = nil
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        let retried = try await cold.registerLocalFiles(selection, storage: .managed) { .init(directory: $0, revision: "fixture-execution") }
        #expect(retried == child.record.id)
        #expect(await cold.snapshot().resources.filter { $0.control.role == .execution }.count == 1)
        #expect(await cold.snapshot().records.first { $0.id == retried }?.registrationState == .registered)
        #expect(try ModelDirectory(output).entries() == files && ModelDirectory(f.source).entries() == original)
        try await cold.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func cancellingLocalManagedAdditionPreservesChildAndReleasesQueue() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = entry(f), server = try await LoopbackServer(f)
        let owner = try await ModelLibrary(stateDirectory: f.state, catalog: [raw, f.entry],
            transport: URLSessionModelRangeTransport(allowsLocalHTTP: true), sourceBaseURL: server.url)
        try await owner.configureRoot(at: f.destination)
        let source = try await owner.registerExisting(at: f.source, catalogID: raw.id)
        let selection = try await owner.inspectLocalFiles(at: f.source, catalogID: raw.id, validatePrepared: nil)
        let original = try ModelDirectory(f.source).entries()
        let (entered, enter) = AsyncStream<Void>.makeStream(), (resumed, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let request = Task {
            try await owner.registerLocalFiles(selection, storage: .managed) { url in
                enter.yield(()); enter.finish()
                for await _ in resumed { break }
                try Task.checkCancellation()
                return .init(directory: url, revision: "fixture-execution")
            }
        }
        for await _ in entered { break }
        let downloads = try await owner.enqueueDownloads([f.entry.id], postAction: .filesOnly)
        #expect(await owner.snapshot().downloads.first?.state == .queued)
        request.cancel(); resume.yield(()); resume.finish()
        await #expect(throws: CancellationError.self) { try await request.value }
        let child = try #require(await owner.snapshot().resources.first { $0.control.parentResourceID?.modelID == source })
        #expect(child.record.registrationState == .unregistered && child.record.storage == .managed)
        #expect(child.record.activeLeaseCount == 0)
        #expect(FileManager.default.fileExists(atPath: try #require(child.record.directory).path))
        #expect(try ModelDirectory(f.source).entries() == original)
        _ = try await waitRecord(owner, id: try #require(downloads.first).resourceID.modelID, matching: { $0.state == .installed })
        #expect(await owner.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        try await owner.shutdown()
    }

    @Test func prepareAdditionHoldsSlotAndBothIdentitiesThroughValidation() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let server = try await LoopbackServer(f)
        let raw = entry(f), eventFile = server.events
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [raw, f.entry],
            transport: URLSessionModelRangeTransport(allowsLocalHTTP: true), sourceBaseURL: server.url)
        try await library.configureRoot(at: f.destination)
        let source = try await library.registerExisting(at: f.source, catalogID: raw.id)
        let before = try ModelDirectory(f.source).entries()
        let parent = f.root.appendingPathComponent("prepared")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let output = try await library.prepareAndRegisterVideo(source, in: parent) { url in
            let current = await library.snapshot()
            let child = try #require(current.resources.first { $0.control.parentResourceID?.modelID == source })
            #expect(current.records.first { $0.id == source }?.activeLeaseCount == 1)
            #expect(child.record.activeLeaseCount == 1)
            await #expect(throws: (any Error).self) { try await library.unregister(source) }
            await #expect(throws: (any Error).self) { try await library.unregister(child.record.id) }
            await #expect(throws: (any Error).self) { try await library.remove(child.record.id) }
            _ = try await library.enqueueDownloads([f.entry.id], postAction: .filesOnly)
            #expect(await library.snapshot().downloads.first?.state == .queued)
            if FileManager.default.fileExists(atPath: eventFile.path) { #expect(try Data(contentsOf: eventFile).isEmpty) }
            return .init(directory: url, revision: "fixture-execution")
        }
        let child = try #require(try await library.preparedAdditionResource(for: source))
        let done = try #require(await library.snapshot().resources.first { $0.id == child })
        #expect(done.record.registrationState == .registered)
        #expect(done.id == output && done.record.activeLeaseCount == 0)
        #expect(await library.storageStatus().external.map(\.id) == [source])
        #expect(try ModelDirectory(f.source).entries() == before)
        try await library.shutdown()
    }

    @Test(arguments: ["validation", "save", "cancel"])
    func prepareAdditionFailureReusesExactPublishedChildAfterColdOpen(kind: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fault = Mutex(false)
        let raw = entry(f)
        var library: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], checkpoint: { point in
            if point == "registration.beforeWrite", fault.withLock({ $0 }) { throw ModelLibraryError.storage("isolated registration write failure") }
        })
        let source = try await library!.registerExisting(at: f.source, catalogID: raw.id)
        let before = try ModelDirectory(f.source).entries()
        fault.withLock { $0 = kind == "save" }
        await #expect(throws: (any Error).self) {
            _ = try await library!.prepareAndRegisterVideo(source, in: f.destination) { url in
                if kind == "validation" { throw ModelLibraryError.integrity("isolated adapter validation failure") }
                if kind == "cancel" { throw CancellationError() }
                return .init(directory: url, revision: "fixture-execution")
            }
        }
        let child = try #require(try await library!.preparedAdditionResource(for: source))
        let failed = try #require(await library!.snapshot().resources.first { $0.id == child })
        #expect(failed.record.registrationState == .unregistered && failed.record.activeLeaseCount == 0)
        let output = try #require(failed.record.directory)
        let published = try ModelDirectory(output).entries()
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.path).count == 1)
        fault.withLock { $0 = false }
        try await library!.shutdown(); library = nil
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        #expect(try await cold.preparedAdditionResource(for: source) == child)
        let retry = try await cold.prepareAndRegisterVideo(source, in: f.root.appendingPathComponent("must-not-create")) {
            .init(directory: $0, revision: "fixture-execution")
        }
        #expect(retry == child)
        #expect(try ModelDirectory(output).entries() == published)
        #expect(try ModelDirectory(f.source).entries() == before)
        #expect(await cold.snapshot().resources.filter { $0.control.role == .execution }.count == 1)
        #expect(await cold.snapshot().resources.first { $0.id == child }?.record.registrationState == .registered)
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("must-not-create").path))
        try await cold.shutdown()
    }
}


extension ModelVideoPreparationTests {
    @Test func replayOfPendingJournalRejectsSubstitutedStage() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = entry(f), blocked = Mutex(false)
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], checkpoint: { point in
            if point == "prepared.beforeWrite" { blocked.withLock { $0 = true } }
            if point.hasSuffix("beforeWrite"), blocked.withLock({ $0 }) { throw ModelLibraryError.storage("fixture fault") }
        })
        let source = try await owner!.registerExisting(at: f.source, catalogID: raw.id)
        await #expect(throws: (any Error).self) {
            _ = try await owner!.prepareAndRegisterVideo(source, in: f.destination) { .init(directory: $0, revision: "fixture-execution") }
        }
        let child = try #require(await owner!.snapshot().resources.first { $0.control.parentResourceID?.modelID == source })
        let output = try #require(child.record.directory)
        await #expect(throws: (any Error).self) { try await owner!.shutdown() }
        owner = nil
        let journal = f.state.appendingPathComponent("prepared-publication.json")
        let bytes = try Data(contentsOf: journal)
        let payload = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let stage = f.destination.appendingPathComponent(try #require(payload["stageLeaf"] as? String))
        try FileManager.default.moveItem(at: output, to: stage)
        let path = stage.appendingPathComponent("model/config.json")
        try Data("do not adopt".utf8).write(to: path, options: .atomic)
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        #expect(await cold.preparedRecoveryIssue != nil)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: journal) == bytes)
        #expect(try Data(contentsOf: path) == Data("do not adopt".utf8))
    }

    @Test(arguments: ["beforeWrite", "afterRename"])
    func preparedInventoryPublicationRecoversWithoutShutdownFlush(boundary: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let blocked = Mutex(false)
        let raw = entry(f)
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], checkpoint: { point in
            if point == "prepared." + boundary { blocked.withLock { $0 = true }; throw ModelLibraryError.storage("isolated prepared inventory failure") }
            if point.hasSuffix("beforeWrite"), blocked.withLock({ $0 }) { throw ModelLibraryError.storage("isolated persistent write failure") }
        })
        let source = try await owner!.registerExisting(at: f.source, catalogID: raw.id)
        let original = try ModelDirectory(f.source).entries()
        await #expect(throws: (any Error).self) {
            _ = try await owner!.prepareAndRegisterVideo(source, in: f.destination) { .init(directory: $0, revision: "fixture-execution") }
        }
        let child = try #require(await owner!.snapshot().resources.first { $0.control.parentResourceID?.modelID == source })
        let output = try #require(child.record.directory), files = try ModelDirectory(output).entries()
        #expect(FileManager.default.fileExists(atPath: f.state.appendingPathComponent("prepared-publication.json").path))
        // Persist remains unavailable: recovery must not rely on a successful quit flush.
        await #expect(throws: (any Error).self) { try await owner!.shutdown() }
        owner = nil
        var cold: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        #expect(try await cold!.preparedAdditionResource(for: source) == child.id)
        #expect(!FileManager.default.fileExists(atPath: f.state.appendingPathComponent("prepared-publication.json").path))
        let retry = try await cold!.prepareAndRegisterVideo(source, in: f.root.appendingPathComponent("unused")) {
            .init(directory: $0, revision: "fixture-execution")
        }
        #expect(retry == child.id)
        #expect(try ModelDirectory(output).entries() == files)
        #expect(try ModelDirectory(f.source).entries() == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.path).count == 1)
        try await cold!.shutdown(); cold = nil
        let again = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        #expect(try await again.resolve(child.record.id).directory.standardizedFileURL.path == output.standardizedFileURL.path)
        #expect(await again.snapshot().resources.first { $0.id == child.id }?.record.registrationState == .registered)
        try await again.shutdown()
    }
}


extension ModelVideoPreparationTests {
    @Test(.timeLimit(.minutes(1))) func actualCancellationDuringPreparedAdditionKeepsPublishedFiles() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = entry(f), owner = try await ModelLibrary(stateDirectory: f.state, catalog: [entry(f)])
        let source = try await owner.registerExisting(at: f.source, catalogID: raw.id)
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let request = Task {
            try await owner.prepareAndRegisterVideo(source, in: f.destination) { url in
                enter.yield(()); enter.finish()
                for await _ in released { break }
                try Task.checkCancellation()
                return .init(directory: url, revision: "fixture-execution")
            }
        }
        for await _ in entered { break }
        request.cancel(); release.yield(()); release.finish()
        await #expect(throws: CancellationError.self) { try await request.value }
        let child = try #require(try await owner.preparedAdditionResource(for: source))
        let record = try #require(await owner.snapshot().resources.first { $0.id == child })
        #expect(record.record.registrationState == .unregistered)
        #expect(await owner.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
        #expect(FileManager.default.fileExists(atPath: try #require(record.record.directory).path))
        try await owner.shutdown()
    }
}


extension ModelVideoPreparationTests {
    @Test(arguments: ["unavailable", "replaced", "source-removed"])
    func unavailablePreparedRecoveryDoesNotBlockOtherInventory(kind: String) async throws {
        let f = try LibraryFixture(); defer { _ = chmod(f.destination.path, 0o700); f.clean() }
        let blocked = Mutex(false), raw = entry(f)
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], checkpoint: { point in
            if point == "prepared.beforeWrite" { blocked.withLock { $0 = true }; throw ModelLibraryError.storage("fixture publication failure") }
            if point.hasSuffix("beforeWrite"), blocked.withLock({ $0 }) { throw ModelLibraryError.storage("fixture write blocked") }
        })
        let source = try await owner!.registerExisting(at: f.source, catalogID: raw.id)
        let otherFiles = f.root.appendingPathComponent("other-original")
        try f.writeModel(at: otherFiles)
        let other = try await owner!.registerExisting(at: otherFiles, catalogID: raw.id)
        await #expect(throws: (any Error).self) {
            _ = try await owner!.prepareAndRegisterVideo(source, in: f.destination) { .init(directory: $0, revision: "fixture-execution") }
        }
        let child = try #require(await owner!.snapshot().resources.first { $0.control.parentResourceID?.modelID == source })
        if kind == "source-removed" {
            blocked.withLock { $0 = false }; try await owner!.remove(source)
            blocked.withLock { $0 = true }
        }
        try? await owner!.shutdown(); owner = nil
        if kind == "unavailable" { #expect(chmod(f.destination.path, 0) == 0) }
        if kind == "replaced" {
            try FileManager.default.moveItem(at: f.destination, to: f.root.appendingPathComponent("original-destination"))
            try FileManager.default.createDirectory(at: f.destination, withIntermediateDirectories: false)
        }
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        let state = await cold.snapshot()
        #expect(state.resources.contains { $0.record.id == other })
        #expect(state.resources.first { $0.id == child.id }?.record.availability == .unavailable)
        #expect(state.resources.first { $0.id == child.id }?.record.error != nil)
        #expect(FileManager.default.fileExists(atPath: f.state.appendingPathComponent("prepared-publication.json").path))
        await #expect(throws: (any Error).self) { try await cold.preparedAdditionResource(for: source) }
        if kind == "unavailable" {
            #expect(chmod(f.destination.path, 0o700) == 0)
            #expect(try await cold.preparedAdditionResource(for: source) == child.id)
            #expect(await cold.snapshot().resources.first { $0.id == child.id }?.record.error == nil)
        }
        try await cold.shutdown()
    }
}


extension ModelVideoPreparationTests {
    @Test(arguments: ["remove", "unregister", "register"])
    func pendingPreparedPublicationCannotResurrectExplicitCommands(action: String) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let fail = Mutex(true), raw = entry(f)
        var owner: ModelLibrary? = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], checkpoint: { point in
            if point == "prepared.beforeWrite", fail.withLock({ $0 }) { throw ModelLibraryError.storage("fixture inventory failure") }
        })
        let source = try await owner!.registerExisting(at: f.source, catalogID: raw.id)
        await #expect(throws: (any Error).self) {
            _ = try await owner!.prepareAndRegisterVideo(source, in: f.destination) { .init(directory: $0, revision: "fixture-execution") }
        }
        let child = try #require(await owner!.snapshot().resources.first { $0.control.parentResourceID?.modelID == source })
        // Removal cannot claim success while its exact durable publication is blocked.
        await #expect(throws: (any Error).self) { try await owner!.remove(child.record.id) }
        #expect(await owner!.snapshot().resources.contains { $0.id == child.id })
        fail.withLock { $0 = false }
        switch action {
        case "remove": try await owner!.remove(child.record.id)
        case "unregister": try await owner!.unregister(child.record.id)
        default: try await owner!.registerPreparedResource(child.id) { .init(directory: $0, revision: "fixture-execution") }
        }
        #expect(!FileManager.default.fileExists(atPath: f.state.appendingPathComponent("prepared-publication.json").path))
        try await owner!.shutdown(); owner = nil
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        let current = await cold.snapshot().resources.first { $0.id == child.id }
        if action == "remove" { #expect(current == nil) }
        else { #expect(current?.record.registrationState == (action == "register" ? .registered : .unregistered)) }
        #expect(FileManager.default.fileExists(atPath: try #require(child.record.directory).path))
        try await cold.shutdown()
    }
}

extension ModelVideoPreparationTests {
    @Test(arguments: [false, true], [ExternalVideoExecutionProfile.ltx23BF16Full, .ltx23Q8GemmaQ4])
    func rawLTXFoldersAddOnceWithoutUserManifestAndKeepExactCopy(split: Bool, profile: ExternalVideoExecutionProfile) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let pack = f.root.appendingPathComponent("raw-layout")
        var files = [ModelFile]()
        for prefix in ["model", "text_encoder"] {
            for file in f.entry.files {
                let path = prefix + "/" + file.path, target = pack.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try f.contents[file.path]!.write(to: target)
                files.append(.init(path: path, size: file.size, sha256: file.sha256))
            }
        }
        let entry = ModelCatalogEntry(id: "local-" + profile.rawValue, title: "Raw LTX fixture", repository: "fixture/raw",
            revision: profile.modelRevision, files: files, workflowProfileID: "d.video." + profile.rawValue,
            workflowIdentity: "video:" + profile.modelIdentity, preparation: .required, localPreparedOnly: true).testInventory()
        let failSave = Mutex(false), failCopy = Mutex(false), failBoundary = Mutex(false), failJournal = Mutex(false)
        let exactThreshold = entry.totalBytes + UInt64(try JSONEncoder().encode(ExternalVideoModelManifest(profile: profile)).count) + 64 * 1024 * 1024
        var library: ModelLibrary! = try await ModelLibrary(stateDirectory: f.state, catalog: [entry], availableBytesOverride: exactThreshold, checkpoint: { point in
            if point == "localVideo.encoderCreated", failBoundary.withLock({ $0 }) { throw CancellationError() }
            if point == "localVideo.journalPublished", failJournal.withLock({ $0 }) { throw ModelLibraryError.storage("Controlled journal directory sync failure") }
            if point == "localVideo.copy", failCopy.withLock({ $0 }) { throw CancellationError() }
            if point == "registration.beforeWrite", failSave.withLock({ $0 }) { throw ModelLibraryError.storage("Controlled registration write failure") }
        })
        try await library.configureRoot(at: f.destination)
        let source = split ? pack.appendingPathComponent("model") : pack
        var selection = try #require(await library.inspectLocalCandidates(at: source, validatePrepared: nil).first)
        #expect(!selection.prepared && !selection.supportsOriginal && selection.needsTextEncoder == split)
        if split {
            await #expect(throws: (any Error).self) { try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: { .init(directory: $0, revision: profile.modelIdentity) }) }
            selection = try await library.selectLocalTextEncoder(selection, at: pack.appendingPathComponent("text_encoder"))
        }
        let initialSpace = try #require(await library.localFileSpace(selection))
        let expectedMarker = try JSONEncoder().encode(ExternalVideoModelManifest(profile: profile))
        #expect(initialSpace.retainedBytes == entry.totalBytes + UInt64(expectedMarker.count))
        #expect(initialSpace.additionalBytes == initialSpace.retainedBytes)
        #expect(initialSpace.requiredFreeBytes == initialSpace.additionalBytes + 64 * 1024 * 1024)
        #expect(initialSpace.availableBytes == initialSpace.requiredFreeBytes)
        var before = try ModelDirectory(pack).entries()
        let exactFiles = files
        let validate: @Sendable (URL) async throws -> ModelReference = { url in
            let manifest = try JSONDecoder().decode(ExternalVideoModelManifest.self, from: Data(contentsOf: url.appendingPathComponent(ExternalVideoModelManifest.filename)))
            try manifest.validate()
            #expect(manifest.profile == profile)
            _ = try ModelDirectory(url).verifyRequired(exactFiles)
            return .init(directory: url, revision: manifest.profile.modelIdentity)
        }
        await #expect(throws: (any Error).self) { try await library.registerLocalFiles(selection, storage: .external, validatePrepared: validate) }
        // Layout/size inspection is not acceptance: a wrong encoder with the
        // same size must fail digest verification without publishing anything.
        let encoderLeaf = pack.appendingPathComponent("text_encoder/" + f.entry.files[0].path)
        let originalEncoder = try Data(contentsOf: encoderLeaf)
        try Data(repeating: 0x7F, count: originalEncoder.count).write(to: encoderLeaf)
        await #expect(throws: (any Error).self) { try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) }
        #expect(await library.snapshot().records.isEmpty)
        try originalEncoder.write(to: encoderLeaf)
        before = try ModelDirectory(pack).entries()
        failCopy.withLock { $0 = true }
        await #expect(throws: (any Error).self) { try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) }
        failCopy.withLock { $0 = false }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Staging").path).isEmpty)
        #expect(await library.snapshot().records.isEmpty)
        if split {
            failBoundary.withLock { $0 = true }
            await #expect(throws: (any Error).self) { try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) }
            failBoundary.withLock { $0 = false }
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Staging").path).isEmpty)
        }
        // Journal rename can succeed even when its directory sync fails. Keep
        // the completed bytes and let the existing publication recovery finish.
        failJournal.withLock { $0 = true }
        await #expect(throws: (any Error).self) { try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) }
        failJournal.withLock { $0 = false }
        #expect(FileManager.default.fileExists(atPath: f.state.appendingPathComponent("local-publication.json").path))
        let stagedID = try #require(FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Staging").path).first)
        #expect(FileManager.default.fileExists(atPath: f.destination.appendingPathComponent(".d-model-library/Staging/" + stagedID + "/Content/D-VIDEO-PACK.json").path))
        // First acceptance must finish registration, not require a second attempt
        // to escape a completed copy worker's busy gate.
        let id = try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate)
        let record = try #require(await library.snapshot().records.first)
        #expect(record.id == id && record.registrationState == .registered)
        #expect(id.description == stagedID)
        #expect(try ModelDirectory(pack).entries() == before)
        let output = try #require(record.directory), copied = try ModelDirectory(output).entries()
        failSave.withLock { $0 = true }
        await #expect(throws: (any Error).self) { try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) }
        failSave.withLock { $0 = false }
        #expect(try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) == id)
        #expect(await library.snapshot().records.count == 1)
        #expect(try ModelDirectory(output).entries() == copied)
        do {
            _ = try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: { .init(directory: $0, revision: "wrong-exact-identity") })
            Issue.record("A different validated model identity must be rejected")
        } catch let issue as DIssue {
            #expect(issue.code == "modelManagement.local.filesChanged")
        }
        #expect(try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) == id)
        // A second selected source is a separate addition, not an arbitrary first
        // same-catalog installation. It keeps its own exact source identity.
        let otherPack = f.root.appendingPathComponent("other-raw-layout")
        try FileManager.default.copyItem(at: pack, to: otherPack)
        let otherSelection = try #require(await library.inspectLocalCandidates(at: otherPack, validatePrepared: nil).first)
        let otherID = try await library.registerLocalFiles(otherSelection, storage: .managed, validatePrepared: validate)
        #expect(otherID != id)
        #expect(await library.snapshot().records.count == 2)
        try await library.shutdown(); library = nil
        // Registration retry needs no new copy budget, including after cold read.
        var lowSpace: ModelLibrary! = try await ModelLibrary(stateDirectory: f.state, catalog: [entry], availableBytesOverride: 0)
        #expect(try await lowSpace.localFileSpace(selection)?.additionalBytes == 0)
        #expect(try await lowSpace.localFileSpace(selection)?.requiredFreeBytes == 0)
        #expect(try await lowSpace.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) == id)
        try Data("Unrelated source notes".utf8).write(to: source.appendingPathComponent("README.local.txt"))
        var inspectedAgain = try #require(await lowSpace.inspectLocalCandidates(at: source, validatePrepared: nil).first)
        if split { inspectedAgain = try await lowSpace.selectLocalTextEncoder(inspectedAgain, at: pack.appendingPathComponent("text_encoder")) }
        #expect(try await lowSpace.registerLocalFiles(inspectedAgain, storage: .managed, validatePrepared: validate) == id)
        await #expect(throws: (any Error).self) {
            let third = f.root.appendingPathComponent("third-raw-layout")
            try FileManager.default.copyItem(at: pack, to: third)
            let fresh = try #require(await lowSpace.inspectLocalCandidates(at: third, validatePrepared: nil).first)
            _ = try await lowSpace.registerLocalFiles(fresh, storage: .managed, validatePrepared: validate)
        }
        try await lowSpace.shutdown(); lowSpace = nil
        try FileManager.default.moveItem(at: pack, to: pack.appendingPathExtension("disconnected"))
        _ = try await validate(output)
        let cold = try await ModelLibrary(stateDirectory: f.state, catalog: [entry])
        #expect(await cold.snapshot().records.first?.id == id)
        #expect(await cold.snapshot().records.first?.registrationState == .registered)
        try await cold.shutdown()
    }
}


extension ModelVideoPreparationTests {
    @Test func localCopySpaceUsesExactFilesAndPublishedCopy() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let library = try await f.library(availableBytes: 128 * 1024 * 1024)
        try await library.configureRoot(at: f.destination)
        let selection = try #require(await library.inspectLocalCandidates(at: f.source, validatePrepared: nil).first)
        let before = try #require(await library.localFileSpace(selection))
        #expect(before.retainedBytes == f.entry.totalBytes && before.additionalBytes == f.entry.totalBytes)
        #expect(before.requiredFreeBytes == f.entry.totalBytes + 64 * 1024 * 1024)
        #expect(before.availableBytes == 128 * 1024 * 1024)
        let copy = try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: nil)
        let after = try #require(await library.localFileSpace(selection))
        #expect(after.retainedBytes == before.retainedBytes && after.additionalBytes == 0 && after.requiredFreeBytes == 0)
        let output = try await library.resolve(copy).directory
        try Data("changed".utf8).write(to: output.appendingPathComponent("config.json"))
        await #expect(throws: (any Error).self) { _ = try await library.localFileSpace(selection) }
        try await library.shutdown()
    }

    @Test func localPreparationSpaceFailurePrecedesRegistrationAndWrites() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = entry(f)
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [raw], availableBytesOverride: 0)
        try await library.configureRoot(at: f.destination)
        let before = try ModelDirectory(f.source).entries()
        let selection = try await library.inspectLocalFiles(at: f.source, catalogID: raw.id, validatePrepared: nil)
        do {
            _ = try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: { .init(directory: $0, revision: "fixture-execution") })
            Issue.record("A managed preparation must stop before writing when capacity is insufficient")
        } catch let error as ModelLibraryError {
            guard case .insufficientSpace = error else { Issue.record("Wrong failure: \(error)"); return }
        }
        #expect(await library.snapshot().records.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.appendingPathComponent(".d-model-library/Installations").path).isEmpty)
        #expect(try ModelDirectory(f.source).entries() == before)
        try await library.shutdown()
    }

    @Test(arguments: [false, true])
    func managedRawPreparationReusesRawOwnerAndCountsBothRetainedPackages(ltx: Bool) async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let raw = ltx ? ModelCatalogEntry(id: "ltx-2.5-bf16", title: "LTX controlled fixture", repository: "fixture/model",
            revision: "e378b7e1b50fcb1795fce74219b40bb0b1ede1e2", files: f.entry.files,
            workflowProfileID: "d.video.ltx-2.5-dev-bf16-full-v1", workflowIdentity: "video:fixture-execution", preparation: .required).testInventory() :
            ModelCatalogEntry(id: "minimax-h3-fl2va-bf16", title: "H3 controlled fixture", repository: "fixture/model",
            revision: "42ed227ee7df40d41602854ae760620d6eb651fe", files: f.entry.files,
            workflowProfileID: "d.video.minimax-h3-fl2va-bf16-full-v1", workflowIdentity: "video:fixture-execution", preparation: .required).testInventory()
        let library = try await ModelLibrary(stateDirectory: f.state, catalog: [raw])
        try await library.configureRoot(at: f.destination)
        let original = try await library.registerExisting(at: f.source, catalogID: raw.id, storage: .managed)
        let rawRecord = try #require(await library.snapshot().records.first { $0.id == original })
        let rawURL = try #require(rawRecord.directory)
        let rawFiles = try ModelDirectory(rawURL).entries()
        let selection = try await library.inspectLocalFiles(at: rawURL, catalogID: raw.id, validatePrepared: nil)
        let space = try #require(await library.localFileSpace(selection))
        #expect(space.retainedBytes == raw.totalBytes + space.additionalBytes)
        #expect(space.additionalBytes > raw.totalBytes && space.additionalBytes < raw.totalBytes + 65_536)
        await #expect(throws: (any Error).self) { _ = try await library.registerLocalFiles(selection, storage: .external, validatePrepared: nil) }
        let validate: @Sendable (URL) async throws -> ModelReference = { .init(directory: $0, revision: "fixture-execution") }
        let copy = try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate)
        #expect(copy != original)
        #expect(await library.snapshot().resources.filter { $0.record.storage == .managed }.count == 2)
        #expect(try ModelDirectory(rawURL).entries() == rawFiles)
        let reused = try #require(await library.localFileSpace(selection))
        #expect(reused.additionalBytes == 0 && reused.requiredFreeBytes == 0 && reused.retainedBytes == space.retainedBytes)
        #expect(try await library.registerLocalFiles(selection, storage: .managed, validatePrepared: validate) == copy)
        let output = try await library.resolve(copy).directory
        let preparedSelection = try await library.inspectLocalFiles(at: output, catalogID: raw.id, validatePrepared: validate)
        let preparedSpace = try #require(await library.localFileSpace(preparedSelection))
        #expect(preparedSpace.additionalBytes == 0 && preparedSpace.retainedBytes == space.additionalBytes)
        try await library.shutdown()
    }

    @Test func fixedWanSpaceCountsConvertedPrecisionAndTokenizerNotRawCheckpoint() throws {
        let entry = try #require(ModelCatalog.entries().first { $0.id == "wan21-t2v-1.3b-bf16" })
        let measured = entry.additionalPreparationBytes
        let budget = try #require(measured)
        #expect(budget == 14_742_534_348 + 1_261 * 4_096 + 21_454_081 + 2 * 1_024 * 1_024)
        #expect(budget < entry.totalBytes)
        let changed = ModelCatalogEntry(id: entry.id, title: entry.title, repository: entry.repository,
            revision: entry.revision, files: Array(entry.files.dropLast()), preparation: .required)
        #expect(changed.additionalPreparationBytes == nil)
    }
}

private extension ModelLibrary {
    /// Only an explicit preparation/add command opts in. Old files-only download
    /// intent is unchanged. Keep the preparation slot until validation and save end.
    func prepareAndRegisterVideo(_ id: ModelID, in parent: URL,
        validate: @escaping @Sendable (URL) async throws -> ModelReference) async throws -> ModelResourceID {
        if let child = try preparedAdditionResource(for: id) {
            try await registerPreparedResource(child, validate: validate)
            return child
        }
        let output = try await prepareVideo(id, in: parent, checkpoint: { _ in }, completeAddition: validate)
        guard let child = try preparedAdditionResource(for: id), try stored(child.modelID).record.directory?.standardizedFileURL.path == output.standardizedFileURL.path else {
            throw ModelLibraryError.integrity("Prepared model identity changed after addition.", presentationCode: "model.failure.preparedIdentityChangedAfterAddition")
        }
        return child
    }
}
