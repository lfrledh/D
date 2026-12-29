import DTestSupport
import CryptoKit
import Darwin
import DInference
import Foundation
import Synchronization
import Testing
@testable import DWorkbench

@Suite(.serialized)
struct DownloadManagementTests {
    func wait(_ library: ModelLibrary, _ condition: (ModelLibrarySnapshot) -> Bool) async throws -> ModelLibrarySnapshot {
        for _ in 0..<500 {
            let value = await library.snapshot()
            if condition(value) { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ModelLibraryError.storage("Fixture condition timed out")
    }
    func entry(_ f: LibraryFixture, id: String, preparation: ModelPreparation = .none, single: Bool = false) -> ModelCatalogEntry {
        .init(id: id, title: id, repository: "fixture/" + id, revision: f.entry.revision,
              files: single ? [f.entry.files[0]] : f.entry.files, imageProfile: .flux2Klein, preparation: preparation)
    }
    func library(_ f: LibraryFixture, transport: FixtureTransfer, catalog: [ModelCatalogEntry]? = nil,
                         fault: FixtureFault = FixtureFault(), clock: FixtureClock? = nil) async throws -> ModelLibrary {
        try await ModelLibrary(stateDirectory: f.state, catalog: catalog ?? [f.entry], transport: transport,
            now: { clock?.now ?? Date() }, sleepUntil: { deadline in
                if let clock { try await clock.sleep(until: deadline) }
                else { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            }, checkpoint: { try fault.check($0) })
    }

    // A remount changes st_dev without changing the original volume or inode.
    // Alter only persisted fixture metadata; no system mount/permission changes.
    func simulateRemountedIndex(_ f: LibraryFixture, volume: String? = nil) throws {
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

}

final class FixtureFault: Sendable {
    private let point = Mutex<String?>(nil)
    func arm(_ value: String) { point.withLock { $0 = value } }
    func clear() { point.withLock { $0 = nil } }
    func check(_ value: String) throws {
        if point.withLock({ $0 == value }) { throw ModelLibraryError.storage("Injected " + value) }
    }
}
actor FixtureTransfer: ModelRangeTransport {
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
final class FixtureClock: Sendable {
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
}

extension DownloadManagementTests {
    // Change only the closed reader's index. Use IDs rather than assuming save order.
    func r51OrderReader(_ f: LibraryFixture, first: ModelID, second: ModelID) throws {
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

    @discardableResult
    func r51ExpectRejected(_ reference: ModelReference, by engine: any InferenceEngine,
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

}

actor FixtureInferenceEngine: InferenceEngine {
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





// DDM finite independent review regression — append in this existing test file
// so its private fixtures are reused. These are macOS service tests, not GUI tests.

actor IndependentReviewValidationGate {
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


// Approved download-manager commands: exact attempt, queue scope, durable intent.














extension DownloadManagementTests {
    @Test func aceSourceCorrectionKeepsExactFilesTaskAndSnapshot() async throws {
        let f = try LibraryFixture(); defer { f.clean() }
        let current = try #require(ModelCatalog.entries().first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        let old = ModelLibrary.legacySourceEntry(current), transport = FixtureTransfer([:])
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
}

extension DownloadManagementTests {
    func preparedDownloadEntry(_ f: LibraryFixture, ltx: Bool = false) -> ModelCatalogEntry {
        .init(id: ltx ? "ltx-2.5-bf16" : "minimax-h3-fl2va-bf16", title: "Prepared fixture",
            repository: "fixture/prepared", revision: ltx ? "e378b7e1b50fcb1795fce74219b40bb0b1ede1e2" : "42ed227ee7df40d41602854ae760620d6eb651fe",
            files: f.entry.files, workflowProfileID: ltx ? "d.video.ltx-2.5-dev-bf16-full-v1" : "d.video.minimax-h3-fl2va-bf16-full-v1",
            preparation: .required).testInventory()
    }
    func preparedRevision(_ entry: ModelCatalogEntry) throws -> String {
        try #require(ModelVideoPreparation.profile(for: entry)) + "@" + entry.revision
    }
    func waitForValidator(_ gate: DownloadPreparationGate) async throws {
        for _ in 0..<500 {
            if await gate.entered { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Preparation validator did not enter")
        throw ModelLibraryError.storage("Fixture validator timed out")
    }

}
