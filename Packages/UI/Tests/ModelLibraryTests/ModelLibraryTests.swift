import CryptoKit
import Darwin
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite(.serialized)
struct ModelLibraryTests {
    @Test func declaredAdmissionRequiresExactConfigurationEvenForIdenticalFiles() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let other = ModelCatalogEntry(id: "sibling", title: "Sibling", repository: f.entry.repository,
            revision: f.entry.revision, files: f.entry.files, imageProfile: f.entry.imageProfile)
        let entries = [f.entry, other]
        func addBoth() async throws -> (ModelID, ModelID) {
            let library = try await ModelLibrary(stateDirectory: f.state, catalog: entries)
            let first = try await library.registerExisting(at: f.source, catalogID: f.entry.id)
            let second = try await library.registerExisting(at: f.source, catalogID: other.id)
            #expect(first != second)
            try await library.shutdown()
            return (first, second)
        }
        let (first, second) = try await addBoth()
        let reopened = try await ModelLibrary(stateDirectory: f.state, catalog: entries)
        for (key, exact, wrong) in [(first, f.entry.id, other.id), (second, other.id, f.entry.id)] {
            let reference = try await reopened.resolve(key)
            await #expect(throws: ModelLibraryError.self) {
                _ = try await reopened.acquireKnownResource(reference, catalogID: wrong)
            }
            let allowed = try await reopened.acquireKnownResource(reference, catalogID: exact)
            let lease = try #require(allowed)
            #expect(lease.modelID == key)
            await reopened.release(lease)
        }
        let ambiguous = ModelReference(directory: f.source, revision: f.entry.revision)
        await #expect(throws: ModelLibraryError.self) {
            _ = try await reopened.acquireKnownResource(ambiguous)
        }
        try await reopened.shutdown()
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

    func expectSameVerifiedSource(_ library: ModelLibrary, id: ModelID,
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

    @Test(arguments: ["../escape", "/absolute", "x//y", "x/./y", "x\\y"])
    func rejectsCatalogPathEscapes(path: String) async throws {
        let fixture = try LibraryFixture(); defer { fixture.clean() }
        let entry = ModelCatalogEntry(id: "bad", title: "bad", repository: "fixture/model", revision: fixture.entry.revision,
            files: [.init(path: path, size: 1, sha256: String(repeating: "0", count: 64))], imageProfile: .flux2Klein)
        await #expect(throws: ModelLibraryError.self) { _ = try await ModelLibrary(stateDirectory: fixture.state, catalog: [entry]) }
    }
}

extension ModelLibraryTests {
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
