import CryptoKit
import Darwin
import DInference
import DTestSupport
import Foundation
import Testing
@testable import DWorkbench

private actor ReadinessEngine: InferenceEngine {
    private(set) var submissions = 0
    private(set) var lastModel: ModelReference?
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions += 1
        lastModel = request.model
        throw DIssue("Readiness checks must not generate")
    }
}

private actor ReadinessValidator {
    var calls = 0
    var suspendNext = false
    var failSuspended = true
    var pending: [CheckedContinuation<Void, Never>] = []
    func arm(fail: Bool = true) { suspendNext = true; failSuspended = fail }
    func unblock() { suspendNext = false; finish() }
    func finish() { if !pending.isEmpty { pending.removeFirst().resume() } }
    func validate() async throws {
        calls += 1
        if suspendNext {
            suspendNext = false
            let fail = failSuspended
            await withCheckedContinuation { pending.append($0) }
            if fail { throw DIssue("old inspection failed after a new installation was selected") }
        }
    }
    var waiting: Bool { !pending.isEmpty }
    var pendingCount: Int { pending.count }
}

private extension ModelLibrary {
    func simulateOffline(_ id: ModelID) {
        mutate(id) { $0.record.availability = .unavailable }
    }
}

@Suite(.serialized) @MainActor
struct WorkflowModelReadinessTests {
    /// With a real manifest, only the isolated registration changes, never the source directory.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_IMAGE_MODEL_DIR"] != nil))
    func reconnectedMediaMustStillMatchPreference() async throws {
        try await withColdFixture(indexed: true) { f in
            let path = try #require(ProcessInfo.processInfo.environment["D_TEST_IMAGE_MODEL_DIR"])
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let entry = try #require(ModelCatalog.entries().first { $0.id == ModelCatalog.flux2ID })
            let id = try #require(entry.workflowIdentity)
            let lib = try await ModelLibrary(stateDirectory: f.root.appendingPathComponent("offers"), catalog: [entry])
            do {
                let file = try await lib.registerExisting(at: url, catalogID: entry.id)
                let prefs = WorkflowModelBookmarks(settings: f.settings)
                try prefs.rememberInstallation(identity: id, id: file)
                let owner = await ColdFixture(root: f.root, model: url, bytes: Data(), identity: id,
                    library: lib, settings: f.settings, engine: f.engine, validator: f.validator).owner(at: "media")
                await owner.enableProjectQuick()
                let chat = try #require(owner.chat)
                let sid = try chat.newSession()
                await lib.simulateOffline(file)
                let before = await lib.snapshot()
                try #require(before.runnableResources(identity: id).isEmpty)
                let offers = await owner.verifiedMediaOffers(sessionID: sid)
                #expect(offers.map(\.installation) == [file])
                WorkflowModelReadiness.invalidate(.init(library: ObjectIdentifier(lib), installation: file, identity: id))
                await lib.simulateOffline(file)
                await f.validator.arm(fail: false)
                let pending = Task { await owner.verifiedMediaOffers(sessionID: sid) }
                let end = ContinuousClock.now + .seconds(8)
                while !(await f.validator.waiting), ContinuousClock.now < end { await Task.yield() }
                let reached = await f.validator.waiting
                do { try prefs.rememberInstallation(identity: id, id: ModelID()) }
                catch { Issue.record("\(error)") }
                await f.validator.unblock()
                let rejected = await pending.value
                #expect(reached && rejected.isEmpty)
                #expect(await f.engine.submissions == 0)
                let after = await lib.snapshot()
                #expect(after.records.allSatisfy { $0.activeLeaseCount == 0 })
                #expect(await owner.requestClose())
            } catch { try? await lib.shutdown(); throw error }
            try await lib.shutdown()
        }
    }

    @Test(arguments: [false, true])
    func sameStampDemandNeedsItsOwnValidation(invalidate: Bool) async throws {
        try await withColdFixture(indexed: true) { f in
            let a = await f.owner(at: "original"), b = await f.owner(at: "peer")
            let id = f.identity
            let file = try #require(a.workflowInstallationID(for: id))
            let key = WorkflowModelReadiness.Key(library: ObjectIdentifier(f.library), installation: file, identity: id)
            await f.validator.arm(fail: false)
            let old = Task { await a.verifyPictureTarget(id) }
            let end = ContinuousClock.now + .seconds(3)
            while !(await f.validator.waiting), ContinuousClock.now < end { await Task.yield() }
            #expect(await f.validator.waiting)
            if invalidate { WorkflowModelReadiness.invalidate(key) }
            let fresh = Task { await b.verifyPictureTarget(id) }
            let limit = ContinuousClock.now + .seconds(3)
            @MainActor func reached() -> Bool {
                invalidate ? b.explicitModelReadiness[id] == .available : b.explicitModelChecking.contains(id)
            }
            while !reached(), ContinuousClock.now < limit { await Task.yield() }
            #expect(reached())
            await f.validator.unblock()
            let accepted = await old.value
            #expect(accepted == !invalidate)
            #expect(await fresh.value)
            #expect(await b.verifyPictureTarget(id))
            #expect(await f.validator.calls == (invalidate ? 2 : 1))
            #expect(await f.library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            #expect(await a.requestClose())
            #expect(await b.requestClose())
        }
    }

    @Test(arguments: [false, true])
    func concurrentPanelCheckMustNotLoseVerifiedDemand(changeFile: Bool) async throws {
        try await withColdFixture(indexed: true) { f in
            let owner = await f.owner(at: "same-owner")
            let id = f.identity
            owner.refreshWorkflowModels()
            owner.observeModelAvailability(await f.library.snapshot(), demanded: [])
            await f.validator.arm(fail: false)
            let demand = Task { await owner.verifyPictureTarget(id) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await f.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            let reached = await f.validator.waiting
            let old = owner.modelReadinessRequests[id]
            let panel = Task { await owner.checkExplicitModelReadiness(for: [id]) }
            let limit = ContinuousClock.now + .seconds(3)
            while owner.modelReadinessRequests[id] == old && ContinuousClock.now < limit { await Task.yield() }
            let joined = owner.modelReadinessRequests[id].map { $0 != old } ?? false
            if changeFile {
                do {
                    try Data(repeating: 0x42, count: f.bytes.count + 1).write(to: f.model.appendingPathComponent("weights.bin"))
                } catch { Issue.record("Fixture rewrite failed: \(error)") }
            }
            await f.validator.unblock()
            let accepted = await demand.value
            await panel.value
            #expect(reached && joined)
            #expect(accepted == !changeFile)
            #expect(owner.explicitModelReadiness[id] == (changeFile ? .unavailable : .available))
            #expect(!owner.explicitModelChecking.contains(id))
            #expect(await f.validator.calls == 1)
            #expect(await f.engine.submissions == 0)
            #expect(await f.library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            #expect(await owner.requestClose())
        }
    }

    // Two installed Klein routes. A still appears in the inventory, but its
    // file disappeared, its recipe rejects layered loading, or it only fits 512.
    @Test(arguments: ["offline", "layered", "width", "both", "neither"])
    func r5CanvasChecksCurrentFilesAndRecipeBeforeCounting(_ scenario: String) async throws {
        let other = try #require(KleinRegistration.all.first { $0.offered && !$0.q8 })
        try await withColdFixture(secondKlein: other) { fixture in
            let directory = fixture.root.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try fixture.bytes.write(to: directory.appendingPathComponent("weights.bin"))
            let second = try await fixture.library.registerExisting(at: directory, catalogID: other.id)
            let operation = "d.image.generate"
            let recipe = WorkflowImageRecipe(preflight: { node, _ in
                if node.parameters["loadingStrategy"] == .text("ssdLayered") {
                    throw DIssue("Fixture rejects layered loading")
                }
            }, ordered: { _, _, _, _ in throw DIssue("Must not generate") })
            let validator = ReadinessValidator()
            let adapter = WorkflowModelAdapter(kind: .image, modelRevision: other.revision,
                operationID: operation, title: other.title, backendID: "fixture.other",
                imageRecipe: scenario == "layered" ? recipe : .klein(capability: .scalableKlein4B),
                validateModel: { url in
                    try await validator.validate()
                    return ModelReference(directory: url, revision: other.revision)
                })
            let owner = await fixture.owner(at: "canvas-return", adapters: [adapter])
            await owner.enableProjectQuick()
            let quick = try #require(owner.projectQuick)
            let first = try #require(owner.workflowInstallationID(for: fixture.identity))
            let snapshot = await fixture.library.snapshot()
            owner.observeModelAvailability(snapshot, demanded: [])
            try #require(snapshot.uniqueRunnableResource(identity: fixture.identity)?.record.id == first)
            try #require(snapshot.uniqueRunnableResource(identity: adapter.identity)?.record.id == second)
            var node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
            node.parameters["promptText"] = .text("B")
            switch scenario {
            case "offline":
                try FileManager.default.moveItem(at: directory, to: fixture.root.appendingPathComponent("offline"))
            case "layered": node.parameters["loadingStrategy"] = .text("ssdLayered")
            case "width": node.parameters["width"] = .integer(768)
            case "neither": node.parameters["steps"] = .integer(5)
            default: break
            }
            let result = await owner.verifiedQuickInstallations(for: node, isCurrent: { true })
            let verified = try #require(result)
            let useFirst = scenario == "offline" || scenario == "layered"
            let useSecond = scenario == "width"
            let expected = useFirst ? fixture.identity : (useSecond ? adapter.identity : "")
            let expectedFiles: [String: ModelID] = useFirst ? [fixture.identity: first] : (useSecond ? [adapter.identity: second] : [:])
            #expect(verified == expectedFiles)
            try #require(quick.useSettings(node, verifiedInstallations: verified))
            #expect(quick.draft?.node.parameters["modelID"] == .text(expected))
            #expect(quick.canStart == (useFirst || useSecond))
            #expect(await fixture.validator.calls == (useFirst ? 1 : 0))
            #expect(await validator.calls == (useSecond ? 1 : 0))
            #expect(await fixture.engine.submissions == 0)
            #expect(await fixture.library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            #expect(await owner.requestClose())
        }
    }

    @Test func r5PreparedBindingRejectsEditsAndCommitsOnlyOnce() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "prepared-binding")
            await owner.enableProjectQuick()
            let quick = try #require(owner.projectQuick)
            let operation = "d.image.generate"
            let node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
            try #require(quick.useSettings(node, verifiedInstallations: [:]))
            let initial = try #require(quick.draft)
            let stale = try quick.prepareModelSelection(operationID: operation, modelID: fixture.identity)
            #expect(quick.draft == initial)
            quick.setParameter("promptText", value: .text("Edited B"), draftID: initial.id)
            let edited = try #require(quick.draft)
            #expect(!stale())
            #expect(quick.draft == edited)
            let commit = try quick.prepareModelSelection(operationID: operation, modelID: fixture.identity)
            #expect(quick.draft == edited)
            #expect(commit())
            let generation = quick.modelSelectionGeneration
            #expect(!commit())
            #expect(quick.modelSelectionGeneration == generation)
            #expect(quick.draft?.node.parameters["modelID"] == .text(fixture.identity))
            #expect(quick.draft?.node.parameters["promptText"] == .text("Edited B"))
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    // B fits in a publication until modelID is filled. A rejected selection
    // must leave both B and the formerly selected installation untouched.
    @Test func r5OversizeBindingKeepsOriginalInstallation() async throws {
        try await withColdFixture { fixture in
            let directory = fixture.root.appendingPathComponent("second")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try fixture.bytes.write(to: directory.appendingPathComponent("weights.bin"))
            let second = try await fixture.library.registerExisting(at: directory, catalogID: ModelCatalog.flux2ID)
            let owner = await fixture.owner(at: "size-limit")
            await owner.enableProjectQuick()
            let quick = try #require(owner.projectQuick)
            let first = try #require(owner.workflowInstallationID(for: fixture.identity))
            let operation = "d.image.generate"
            let node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
            try #require(quick.useSettings(node, verifiedInstallations: [:]))
            let id = try #require(quick.draft?.id)
            var proposed = quick.state
            proposed.revision += 1
            let remaining = 16 * 1024 * 1024 - (try proposed.checkedPublication().count)
            quick.setParameter("promptText", value: .text(String(repeating: "B", count: remaining - 4)), draftID: id)
            try await quick.flush()
            let before = quick.state
            let generation = quick.modelSelectionGeneration
            var checked = false
            do {
                var commit: (@MainActor () -> Bool)?
                _ = try await owner.selectWorkflowInstallation(id: second) { choice in
                    checked = true
                    commit = try quick.prepareModelSelection(operationID: operation, modelID: choice.id)
                }
                _ = commit?()
                Issue.record("Oversize binding passed installation selection")
            } catch let issue as DIssue {
                #expect(issue.code == "project.failure.quickRecordSizeLimit")
            }
            #expect(checked)
            #expect(owner.workflowInstallationID(for: fixture.identity) == first)
            let unchanged = quick.state == before && quick.modelSelectionGeneration == generation
            #expect(unchanged)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test func quitDrainsInvalidatedReadinessAndCanResumeAfterRefusal() async throws {
        defer { ProjectSession.resumeModelReadinessAfterTerminationCancelled() }
        let validator = ReadinessValidator()
        let key = WorkflowModelReadiness.Key(bookmark: Data(UUID().uuidString.utf8), identity: "quit-fixture")
        await validator.arm(fail: false)
        let check = Task { try await WorkflowModelReadiness.check(key, stamps: [], force: true) { try await validator.validate() } }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
        try #require(await validator.waiting)
        WorkflowModelReadiness.invalidate(key)
        var drainFinished = false
        let drain = Task { await ProjectSession.drainModelReadinessForTermination(); drainFinished = true }
        // An invalidated job is still real work; Quit must wait for its validator.
        for _ in 0..<20 { await Task.yield() }
        #expect(!drainFinished)
        await #expect(throws: CancellationError.self) {
            try await WorkflowModelReadiness.check(key, stamps: [], force: true) { try await validator.validate() }
        }
        await #expect(throws: CancellationError.self) {
            try await WorkflowModelReadiness.checkUncached { try await validator.validate() }
        }
        await validator.finish(); _ = try await check.value; await drain.value
        #expect(drainFinished)
        #expect(await validator.calls == 1)
        ProjectSession.resumeModelReadinessAfterTerminationCancelled()
        try await WorkflowModelReadiness.check(key, stamps: [], force: true) { try await validator.validate() }
        #expect(await validator.calls == 2)
        WorkflowModelReadiness.invalidate(key)
    }

    @Test func quitWaitsForColdValidationLeaseAndPreservesRealUsageGate() async throws {
        defer { ProjectSession.resumeModelReadinessAfterTerminationCancelled() }
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "quit-owner")
            owner.refreshWorkflowModels()
            await fixture.validator.arm(fail: false)
            let check = Task { await owner.checkExplicitModelReadiness(for: [fixture.identity]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            #expect(await fixture.library.snapshot().records.contains { $0.activeLeaseCount == 1 })
            #expect(await owner.requestClose())
            var drained = false
            let drain = Task { await ProjectSession.drainModelReadinessForTermination(); drained = true }
            for _ in 0..<20 { await Task.yield() }
            #expect(!drained)
            await fixture.validator.finish(); await check.value; await drain.value
            #expect(drained)
            #expect(await fixture.library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            #expect(await fixture.engine.submissions == 0)
            let id = try #require(try WorkflowModelBookmarks(settings: fixture.settings).installation(for: fixture.identity))
            let actualUsage = try await fixture.library.acquire(id)
            await #expect(throws: ModelLibraryError.self) { try await fixture.library.shutdown() }
            await fixture.library.release(actualUsage)
            ProjectSession.resumeModelReadinessAfterTerminationCancelled()
        }
    }

    @Test func pureRegistrationCannotReplaceExistingSharedInstallation() async throws {
        try await withColdFixture { fixture in
            let second = fixture.root.appendingPathComponent("register-copy")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            try fixture.bytes.write(to: second.appendingPathComponent("weights.bin"))
            let oldID = try #require(try WorkflowModelBookmarks(settings: fixture.settings).installation(for: fixture.identity))
            let owner = await fixture.owner(at: "registration-owner")
            await #expect(throws: DIssue.self) { try await owner.registerExplicitModel(at: second, kind: .image, preserveExistingBinding: true) }
            #expect(owner.workflowInstallationID(for: fixture.identity) == oldID)
            #expect(try await fixture.library.resolve(oldID).directory.path == fixture.model.path)
            #expect(await fixture.library.snapshot().records.count == 2, "A newly registered copy is retained without rebinding the old target")
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }
    @Test func inventoryConfigurationFingerprintRejectsChangedBookmarkWithoutResolvingIt() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "inventory-owner")
            let bookmarks = WorkflowModelBookmarks(settings: fixture.settings)
            try bookmarks.remember(identity: "text:fixture", kind: .text, name: "Fixture", bookmark: Data([1, 2, 3]))
            let first = try #require(owner.modelInventoryConfigurations().first { $0.identity == "text:fixture" })
            #expect(first.selectable && first.location == nil)
            try bookmarks.remember(identity: "text:fixture", kind: .text, name: "Fixture", bookmark: Data([1, 2, 4]))
            #expect(try !owner.modelInventoryConfigurations().contains(first))
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test func lateManagerSelectionCannotRedirectAnotherTargetsSharedInstallation() async throws {
        try await withColdFixture { fixture in
            let second = fixture.root.appendingPathComponent("selection-copy")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            try fixture.bytes.write(to: second.appendingPathComponent("weights.bin"))
            let oldID = try #require(try WorkflowModelBookmarks(settings: fixture.settings).installation(for: fixture.identity))
            let newID = try await fixture.library.registerExisting(at: second, catalogID: ModelCatalog.flux2ID)
            let owner = await fixture.owner(at: "selection-owner")
            var targetCurrent = true, validationCalled = false
            await fixture.validator.arm(fail: false)
            let selecting = Task {
                do {
                    _ = try await owner.selectWorkflowInstallation(id: newID) { _ in
                        validationCalled = true
                        guard targetCurrent else { throw DIssue("fixture target changed") }
                    }
                    Issue.record("Late selection should have been rejected")
                } catch { #expect(error.localizedDescription == "fixture target changed") }
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            targetCurrent = false
            await fixture.validator.finish(); await selecting.value
            #expect(validationCalled)
            #expect(owner.workflowInstallationID(for: fixture.identity) == oldID)
            #expect(await fixture.library.snapshot().records.first { $0.id == newID }?.registrationState == .registered)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test func selectionRefreshesReadinessAndPeerChoicesWithoutChangingDraftOrGraph() async throws {
        try await exercise(staleInspection: false)
    }
    @Test func olderReadinessFailureCannotOverwriteNewValidatedSelection() async throws {
        try await exercise(staleInspection: true)
    }

    @Test func openingSavedGraphChecksItsExactModelsWithoutOpeningLibrary() async throws {
        try await withColdFixture { fixture in
            let first = await fixture.owner(at: "saved-graph")
            await first.openWorkflow()
            let controller = try #require(first.workflow)
            controller.addNode(operationID: "d.image.generate", modelID: fixture.identity)
            try await controller.saveExplicitEdits()
            let graph = try #require(controller.rootGraph)
            #expect(await first.requestClose())
            let cold = await fixture.owner(at: "saved-graph", reopen: true)
            #expect(cold.workflow == nil && !cold.isOpeningWorkflow)
            cold.presentWorkflow(for: cold.workflowOpeningID)
            let deadline = ContinuousClock.now + .seconds(10)
            while cold.explicitModelReadiness[fixture.identity] != .available && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(cold.workflow?.rootGraph == graph)
            #expect(cold.explicitModelReadiness[fixture.identity] == .available)
            #expect(cold.explicitModelReadiness.keys.sorted() == [fixture.identity])
            #expect(await fixture.validator.calls == 1)
            #expect(await fixture.engine.submissions == 0)
            await cold.openWorkflow()
            #expect(await fixture.validator.calls == 1)
            #expect(await cold.requestClose())
        }
    }

    @Test func coldDemandChecksOnlyRequestedInstallationAndCoalescesAcrossOwners() async throws {
        try await withColdFixture { fixture in
            let quick = await fixture.owner(at: "quick")
            let canvas = await fixture.owner(at: "canvas")
            let identity = fixture.identity
            await canvas.openWorkflow()
            canvas.workflow?.addNode(operationID: "d.image.generate", modelID: identity)
            #expect(canvas.openGraphModelIdentities == [identity])
            quick.refreshWorkflowModels()
            canvas.refreshWorkflowModels()
            #expect(quick.explicitModelReadiness[identity] == nil)
            #expect(canvas.explicitModelReadiness[identity] == nil)
            await quick.checkExplicitModelReadiness(for: ["image:missing"])
            #expect(quick.explicitModelReadiness[identity] == nil)
            #expect(quick.explicitModelReadiness["image:missing"] == .unavailable)
            #expect(await fixture.validator.calls == 0)

            await fixture.validator.arm(fail: false)
            let first = Task { await quick.checkExplicitModelReadiness(for: [identity]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            let second = Task { await canvas.checkExplicitModelReadiness(for: [identity]) }
            #expect(quick.explicitModelChecking.contains(identity))
            #expect(quick.explicitModelReadiness[identity] == .unknown)
            while !canvas.explicitModelChecking.contains(identity) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(canvas.explicitModelChecking.contains(identity))
            await fixture.validator.finish()
            await first.value; await second.value
            #expect(await fixture.validator.calls == 1)
            #expect(quick.explicitModelReadiness[identity] == .available)
            #expect(canvas.explicitModelReadiness[identity] == .available)
            #expect(await quick.verifyPictureTarget(identity))
            #expect(await fixture.validator.calls == 1, "Unchanged cold demand reuses successful readiness")
            #expect(await fixture.engine.submissions == 0)

            try Data(repeating: 0x41, count: fixture.bytes.count + 1).write(to: fixture.model.appendingPathComponent("weights.bin"))
            #expect(!(await quick.verifyPictureTarget(identity)))
            #expect(quick.explicitModelReadiness[identity] == .unavailable,
                    "A changed required file must revoke the cached ready state")
            #expect(await fixture.engine.submissions == 0)
            #expect(await quick.requestClose())
            #expect(await canvas.requestClose())
        }
    }

    @Test func successfulValidationCannotPublishAfterFilesChange() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "stale")
            owner.refreshWorkflowModels()
            await fixture.validator.arm(fail: false)
            let check = Task { await owner.checkExplicitModelReadiness(for: [fixture.identity]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            try Data(repeating: 0x42, count: fixture.bytes.count + 1).write(to: fixture.model.appendingPathComponent("weights.bin"))
            await fixture.validator.finish()
            await check.value
            #expect(owner.explicitModelReadiness[fixture.identity] == .unavailable)
            #expect(owner.explicitModelIssues[fixture.identity] != nil)
            #expect(owner.explicitModelIssueCodes[fixture.identity] != nil)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test func legacyStampRevokesSameInodeSameSizeAndRestoredMtime() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("legacy-stamp-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("weights.bin")
        try Data("AAAA".utf8).write(to: file)
        let first = try WorkflowModelReadiness.stamps(in: root)
        var before = stat()
        try #require(lstat(file.path, &before) == 0)
        let key = WorkflowModelReadiness.Key(bookmark: Data([1]), identity: "image:legacy-stamp")
        var validations = 0
        try await WorkflowModelReadiness.check(key, stamps: first, force: false) { validations += 1 }
        #expect(WorkflowModelReadiness.hasSuccess(key, stamps: first))
        let writer = try FileHandle(forWritingTo: file)
        try writer.write(contentsOf: Data("BBBB".utf8))
        try writer.close()
        var times = [before.st_atimespec, before.st_mtimespec]
        var after = stat()
        // The filesystem clock can be coarser than the write. Reapply only the
        // original timestamps until stat independently confirms the ctime edge.
        try await waitForTestState(.seconds(2), poll: .milliseconds(20)) {
            try #require(utimensat(AT_FDCWD, file.path, &times, 0) == 0)
            try #require(lstat(file.path, &after) == 0)
            return before.st_ctimespec.tv_sec != after.st_ctimespec.tv_sec ||
                before.st_ctimespec.tv_nsec != after.st_ctimespec.tv_nsec
        }
        #expect(before.st_ino == after.st_ino && before.st_size == after.st_size)
        #expect(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
                before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)
        let changed = try WorkflowModelReadiness.stamps(in: root)
        #expect(first != changed, "ctime must revoke the legacy success despite restored mtime")
        #expect(!WorkflowModelReadiness.hasSuccess(key, stamps: changed))
        try await WorkflowModelReadiness.check(key, stamps: changed, force: false) { validations += 1 }
        #expect(validations == 2)
        WorkflowModelReadiness.invalidate(key)
    }

    @Test func cancelledReadinessRequestClearsItsCheckingState() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "cancelled")
            owner.refreshWorkflowModels()
            await fixture.validator.arm(fail: false)
            let check = Task { await owner.checkExplicitModelReadiness(for: [fixture.identity]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            #expect(owner.explicitModelChecking.contains(fixture.identity))
            check.cancel()
            await fixture.validator.finish()
            await check.value
            #expect(!owner.explicitModelChecking.contains(fixture.identity))
            #expect(owner.explicitModelReadiness[fixture.identity] != .available)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test(arguments: [false, true])
    func canvasOldInstallationCannotPublishAfterQuickRebind(oldFails: Bool) async throws {
        try await withColdFixture { fixture in
            let second = fixture.root.appendingPathComponent("other-model")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            try fixture.bytes.write(to: second.appendingPathComponent("weights.bin"))
            let oldID = try #require(try WorkflowModelBookmarks(settings: fixture.settings).installation(for: fixture.identity))
            let newID = try await fixture.library.registerExisting(at: second, catalogID: ModelCatalog.flux2ID)
            #expect(newID != oldID)
            let quick = await fixture.owner(at: "quick-rebind")
            let canvas = await fixture.owner(at: "canvas-rebind")
            canvas.refreshWorkflowModels()
            await fixture.validator.arm(fail: oldFails)
            let old = Task { await canvas.checkExplicitModelReadiness(for: [fixture.identity]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            #expect(canvas.explicitModelChecking.contains(fixture.identity))
            _ = try await quick.selectWorkflowInstallation(id: newID)
            #expect(quick.workflowInstallationID(for: fixture.identity) == newID)
            await fixture.validator.arm(fail: false)
            let newer = Task { await canvas.checkExplicitModelReadiness() }
            let newerDeadline = ContinuousClock.now + .seconds(3)
            while (await fixture.validator.pendingCount) < 2 && ContinuousClock.now < newerDeadline { await Task.yield() }
            try #require(await fixture.validator.pendingCount == 2)
            await fixture.validator.finish()
            await old.value
            #expect(canvas.explicitModelReadiness[fixture.identity] != .available)
            #expect(canvas.explicitModelChecking.contains(fixture.identity),
                    "An old completion must not clear the newer request's indicator")
            await fixture.validator.finish()
            await newer.value
            #expect(canvas.explicitModelReadiness[fixture.identity] == .available)
            #expect(!canvas.explicitModelChecking.contains(fixture.identity))
            #expect(await fixture.engine.submissions == 0)
            #expect(await quick.requestClose())
            #expect(await canvas.requestClose())
        }
    }

    @Test(arguments: [false, true])
    func canvasOldResultCannotPublishWhenSharedBindingChanges(oldFails: Bool) async throws {
        try await withColdFixture { fixture in
            let second = fixture.root.appendingPathComponent("replacement")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            try fixture.bytes.write(to: second.appendingPathComponent("weights.bin"))
            let newID = try await fixture.library.registerExisting(at: second, catalogID: ModelCatalog.flux2ID)
            let quick = await fixture.owner(at: "quick-binding")
            let canvas = await fixture.owner(at: "canvas-binding")
            canvas.refreshWorkflowModels()
            await fixture.validator.arm(fail: oldFails)
            let old = Task { await canvas.verifyPictureTarget(fixture.identity) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            _ = try await quick.selectWorkflowInstallation(id: newID)
            await fixture.validator.finish()
            #expect(!(await old.value))
            #expect(canvas.explicitModelReadiness[fixture.identity] != .available)
            #expect(!canvas.explicitModelChecking.contains(fixture.identity))
            await canvas.checkExplicitModelReadiness(for: [fixture.identity])
            #expect(canvas.explicitModelReadiness[fixture.identity] == .available)
            #expect(await fixture.engine.submissions == 0)
            #expect(await quick.requestClose())
            #expect(await canvas.requestClose())
        }
    }

    @Test func rawInstallationIsUnpreparedWithoutSubmittingOrValidating() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "raw")
            owner.refreshWorkflowModels()
            let actual = await fixture.library.snapshot()
            var records = actual.records
            try #require(!records.isEmpty)
            records[0].state = .preparationRequired
            owner.observeModelAvailability(.init(revision: actual.revision + 1, rootURL: actual.rootURL,
                catalog: actual.catalog, records: records, downloadCredentialConnected: actual.downloadCredentialConnected,
                copyProgress: actual.copyProgress))
            #expect(owner.explicitModelReadiness[fixture.identity] == .unprepared)
            #expect(await fixture.validator.calls == 0)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test func recoveredInstallationReopensDraftWithoutGrantingReadiness() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "recovered-library")
            owner.refreshWorkflowModels()
            let id = try #require(owner.workflowInstallationID(for: fixture.identity))
            let graph = owner.workflow?.graphs
            owner.observeModelAvailability(await fixture.library.snapshot())
            try await fixture.library.unregister(id)
            owner.observeModelAvailability(await fixture.library.snapshot())
            #expect(owner.explicitModelReadiness[fixture.identity] == .unavailable)
            try await fixture.library.registerResource(.init(rawValue: id.rawValue))
            owner.observeModelAvailability(await fixture.library.snapshot())
            #expect(owner.explicitModelReadiness[fixture.identity] == .unknown)
            #expect(owner.explicitModelIssues[fixture.identity] == nil)
            #expect(owner.openGraphModelIdentities.isEmpty)
            #expect(await fixture.validator.calls == 0)
            await owner.checkExplicitModelReadiness(for: [fixture.identity])
            #expect(owner.explicitModelReadiness[fixture.identity] == .available)
            #expect(await fixture.validator.calls == 1)
            #expect(owner.workflow?.graphs == graph)
            #expect(owner.workflowInstallationID(for: fixture.identity) == id)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test func unchangedReadyInventoryCannotEraseAdapterFailure() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "adapter-failure")
            owner.refreshWorkflowModels()
            owner.observeModelAvailability(await fixture.library.snapshot())
            await fixture.validator.arm()
            let check = Task { await owner.checkExplicitModelReadiness(for: [fixture.identity]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            await fixture.validator.finish(); await check.value
            let failure = try #require(owner.explicitModelIssues[fixture.identity])
            owner.observeModelAvailability(await fixture.library.snapshot())
            #expect(owner.explicitModelReadiness[fixture.identity] == .unavailable)
            #expect(owner.explicitModelIssues[fixture.identity] == failure)
            #expect(await fixture.validator.calls == 1)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test(arguments: [false, true])
    func delayedRecoveryEventPreservesNewValidation(explicitSelection: Bool) async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "delayed-recovery")
            owner.refreshWorkflowModels()
            let id = try #require(owner.workflowInstallationID(for: fixture.identity))
            try await fixture.library.unregister(id)
            owner.observeModelAvailability(await fixture.library.snapshot())
            try await fixture.library.registerResource(.init(rawValue: id.rawValue))
            if explicitSelection { _ = try await owner.selectWorkflowInstallation(id: id) }
            else { await owner.checkExplicitModelReadiness(for: [fixture.identity]) }
            #expect(owner.explicitModelReadiness[fixture.identity] == .available)
            owner.observeModelAvailability(await fixture.library.snapshot())
            #expect(owner.explicitModelReadiness[fixture.identity] == .available)
            #expect(owner.explicitModelIssues[fixture.identity] == nil)
            await owner.checkExplicitModelReadiness(for: [fixture.identity])
            #expect(await fixture.validator.calls == 1)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @Test func workflowPreferencesRespectFixedNodesAndProjectInstances() async throws {
        try await withColdFixture(indexed: true) { fixture in
            let operation = "d.image.generate", identity = fixture.identity
            let a = await fixture.owner(at: "preference-a")
            let b = await fixture.owner(at: "preference-b")
            let snapshot = await fixture.library.snapshot()
            a.observeModelAvailability(snapshot)
            b.observeModelAvailability(snapshot)
            let installation = try #require(a.workflowInstallationID(for: identity))
            let instance = try #require(a.manifest?.effectiveInstanceID)
            let prefix = "D.Workflow.Selection.v1." + instance.uuidString
            let projectKey = prefix + ".project." + operation, quickKey = prefix + ".quick.image"
            await a.openWorkflow()
            let controller = try #require(a.workflow)
            controller.addNode(operationID: operation)
            try await controller.saveExplicitEdits()
            let node = try #require(controller.selectedNode)
            let automatic = try #require(controller.modelSelection(for: node))
            #expect(automatic.source == .unique && automatic.installation == installation)
            #expect(fixture.settings.object(forKey: projectKey) == nil)
            #expect(fixture.settings.object(forKey: quickKey) == nil)

            try #require(await a.preferWorkflowModel(identity, operation: operation, quick: true))
            #expect(fixture.settings.string(forKey: quickKey) == identity)
            #expect(a.workflowModelPreference(operation: WorkflowModelRoutes.fluxDev, quick: true) == identity)
            #expect(a.workflowModelPreference(operation: "d.text.rewrite", quick: true) == nil)
            #expect(controller.modelSelection(for: node)?.source == .quick)
            let target = try #require(controller.modelSelectionTarget(nodeID: node.id))
            let choice = try #require(controller.modelSelection(for: node))
            controller.bindModel(try controller.validateAutomaticModel(choice, for: target), to: target)
            try await controller.saveExplicitEdits()
            let fixed = try #require(controller.selectedNode)
            let graph = controller.graph
            #expect(fixture.settings.object(forKey: projectKey) == nil)
            try #require(await a.preferWorkflowModel(identity, operation: operation))
            #expect(fixture.settings.string(forKey: projectKey) == identity)
            #expect(a.workflowModelPreference(operation: WorkflowModelRoutes.fluxDev) == nil)
            #expect(controller.graph == graph)
            #expect(controller.modelSelection(for: fixed)?.source == .manual)
            #expect(a.workflowSelection(operation: operation, manual: "image:missing").identity == "image:missing")
            #expect(a.workflowSelection(operation: operation).source == .project)
            #expect(b.workflowSelection(operation: operation).source == .unique)
            #expect(b.workflowModelPreference(operation: operation, quick: true) == nil)
            #expect(await b.preferWorkflowModel(nil, operation: operation) == false)
            controller.followDefault(try #require(controller.modelSelectionTarget(nodeID: node.id)))
            let restored = try #require(controller.selectedNode)
            #expect(restored.parameters["modelID"] == .text(""))
            #expect(controller.modelSelection(for: restored)?.source == .project)
            #expect(controller.services.capturedModelDefaults()["op:" + operation] == identity)
            try await controller.saveExplicitEdits()
            #expect(await a.requestClose())

            let reopened = await fixture.owner(at: "preference-a", reopen: true)
            reopened.observeModelAvailability(await fixture.library.snapshot())
            #expect(reopened.workflowSelection(operation: operation).source == .project)
            try #require(await reopened.preferWorkflowModel(nil, operation: operation))
            #expect(reopened.workflowSelection(operation: operation).source == .quick)
            try #require(await reopened.preferWorkflowModel(nil, operation: operation, quick: true))
            #expect(reopened.workflowSelection(operation: operation).source == .unique)
            #expect(fixture.settings.object(forKey: projectKey) == nil)
            #expect(fixture.settings.object(forKey: quickKey) == nil)
            #expect(reopened.workflowInstallationID(for: identity) == installation)
            #expect(await fixture.engine.submissions == 0)
            #expect(await reopened.requestClose())
            #expect(await b.requestClose())
        }
    }

    @Test func stalePreferenceCommandsCannotWriteOrRebindAnInstallation() async throws {
        try await withColdFixture(indexed: true) { fixture in
            let owner = await fixture.owner(at: "stale-preference")
            let operation = "d.image.generate", identity = fixture.identity
            let second = fixture.root.appendingPathComponent("second-copy")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            try fixture.bytes.write(to: second.appendingPathComponent("weights.bin"))
            let otherID = try await fixture.library.registerExisting(at: second, catalogID: ModelCatalog.flux2ID)
            owner.observeModelAvailability(await fixture.library.snapshot())
            let id = try #require(owner.workflowInstallationID(for: identity))
            #expect(id != otherID)
            #expect(owner.workflowSelection(operation: operation).installation == id)
            #expect(await owner.preferWorkflowModel(identity, operation: "d.text.rewrite") == false)
            #expect(await owner.preferWorkflowModel("", operation: operation) == false)
            await fixture.validator.arm(fail: false)
            var current = true
            let delayed = Task { @MainActor in
                await owner.preferWorkflowModel(identity, operation: operation) { current }
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            let waiting = await fixture.validator.waiting
            current = false
            await fixture.validator.finish()
            #expect(waiting)
            #expect(await delayed.value == false)
            #expect(owner.workflowModelPreference(operation: operation) == nil)
            try #require(await owner.preferWorkflowModel(identity, operation: operation, quick: true))
            try await fixture.library.unregister(id)
            #expect(await owner.preferWorkflowModel(identity, operation: operation) == false)
            owner.observeModelAvailability(await fixture.library.snapshot())
            #expect(owner.workflowModelPreference(operation: operation) == nil)
            #expect(owner.workflowSelection(operation: operation).blocker == .unavailable)
            #expect(owner.workflowSelection(operation: operation).installation == id)
            #expect(await fixture.library.snapshot().uniqueRunnableResource(identity: identity)?.record.id == otherID)
            #expect(owner.workflowModelPreference(operation: operation, quick: true) == identity)
            #expect(await owner.preferWorkflowModel(nil, operation: operation, quick: true, isCurrent: { false }) == false)
            #expect(await owner.preferWorkflowModel(nil, operation: operation, quick: true))
            #expect(owner.workflowInstallationID(for: identity) == id)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }

    @MainActor private struct ColdFixture {
        let root: URL
        let model: URL
        let bytes: Data
        let identity: String
        let library: ModelLibrary
        let settings: UserDefaults
        let engine: ReadinessEngine
        let validator: ReadinessValidator
        func owner(at name: String, reopen: Bool = false, adapters: [WorkflowModelAdapter] = []) async -> ProjectSession {
            let result = ProjectSession(sessionFactory: { _ in
                WorkbenchSession(engine: engine, backendID: "fixture.image",
                    status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                    shutdown: {}, cleanup: {}, validateModel: { _ in try await validator.validate() },
                    modelAdapters: adapters)
            }, settings: settings, modelLibrary: library)
            let url = root.appendingPathComponent(name + ".dproject")
            if reopen { await result.openProject(at: url) }
            else { await result.createProject(at: url) }
            return result
        }
    }

    private func withColdFixture(indexed: Bool = false, secondKlein: KleinRegistration? = nil,
                                 _ body: @MainActor (ColdFixture) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("cold-readiness-" + UUID().uuidString)
        let model = root.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        let bytes = Data("controlled CPU weights".utf8)
        try bytes.write(to: model.appendingPathComponent("weights.bin"))
        let realEntry = try ModelCatalog.flux2()
        let entry = ModelCatalogEntry(id: realEntry.id, title: "Cold Klein registration", repository: "fixture/klein",
            revision: realEntry.revision,
            files: [.init(path: "weights.bin", size: UInt64(bytes.count),
                          sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            imageProfile: .flux2Klein, workflowProfileID: "d.image.generate",
            workflowIdentity: indexed ? "image:" + realEntry.revision : (secondKlein == nil ? nil : realEntry.workflowIdentity))
        var catalog = [entry]
        if let other = secondKlein {
            catalog.append(ModelCatalogEntry(id: other.id, title: other.title, repository: "fixture/other",
                revision: other.revision, files: entry.files, imageProfile: .flux2Klein,
                workflowProfileID: "d.image.generate", workflowIdentity: "image:" + other.revision))
        }
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("library"), catalog: catalog)
        let id = try await library.registerExisting(at: model, catalogID: entry.id)
        let identity = "image:" + entry.revision
        let suite = "D.ColdReadiness." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        try WorkflowModelBookmarks(settings: settings).rememberInstallation(identity: identity, id: id)
        let fixture = ColdFixture(root: root, model: model, bytes: bytes, identity: identity,
                                  library: library, settings: settings, engine: ReadinessEngine(), validator: ReadinessValidator())
        do { try await body(fixture) }
        catch { try? await library.shutdown(); throw error }
        try await library.shutdown()
    }

    private func exercise(staleInspection: Bool) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("readiness-" + UUID().uuidString)
        let model = root.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        let bytes = Data("controlled CPU weights".utf8)
        try bytes.write(to: model.appendingPathComponent("weights.bin"), options: .withoutOverwriting)
        let realEntry = try ModelCatalog.flux2()
        let entry = ModelCatalogEntry(id: realEntry.id, title: "Controlled Klein registration", repository: "fixture/klein",
            revision: realEntry.revision,
            files: [.init(path: "weights.bin", size: UInt64(bytes.count),
                          sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())],
            imageProfile: .flux2Klein, workflowProfileID: "d.image.generate")
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("library"), catalog: [entry])
        let beforeRegistration = await library.snapshot()
        let id = try await library.registerExisting(at: model, catalogID: entry.id)
        let suite = "D.Readiness." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = ReadinessEngine(), validator = ReadinessValidator()
        func owner() -> ProjectSession {
            ProjectSession(sessionFactory: { _ in
                WorkbenchSession(engine: engine, backendID: "fixture.image",
                    status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                    shutdown: {}, cleanup: {}, validateModel: { _ in try await validator.validate() })
            }, settings: settings, modelLibrary: library)
        }
        let quickOwner = owner(), canvasOwner = owner()
        await quickOwner.createProject(at: root.appendingPathComponent("quick.dproject"))
        await canvasOwner.createProject(at: root.appendingPathComponent("canvas.dproject"))
        await canvasOwner.openWorkflow()
        let controller = try #require(canvasOwner.workflow)
        controller.addNode(operationID: "d.image.generate")
        let selected = controller.selectedNodeID
        let graph = controller.graph
        let quick = QuickGenerationController(store: try #require(quickOwner.currentStore),
            makeServices: { try quickOwner.makeExplicitOperationServices() })
        await quick.load()
        quick.select(operationID: "d.image.generate", modelID: "")
        let draft = try #require(quick.draft)
        quick.setParameter("promptText", value: .text("未完成的草稿 e\u{301} 👩🏽‍🎨"), draftID: draft.id)
        let expectedDraft = quick.draft
        let choice = try await quickOwner.selectWorkflowInstallation(id: id)
        #expect(quickOwner.explicitModelReadiness[choice.id] == .available)
        quickOwner.observeModelAvailability(beforeRegistration)
        #expect(quickOwner.explicitModelReadiness[choice.id] == .available,
                "A delayed snapshot from before registration cannot revoke the new validated selection")
        #expect(await validator.calls == 1, "A successful registration must not require a second content verification")
        if staleInspection {
            await validator.arm()
            let old = Task { await quickOwner.checkExplicitModelReadiness() }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await validator.waiting) && ContinuousClock.now < deadline { await Task.yield() }
            try #require(await validator.waiting)
            _ = try await quickOwner.selectWorkflowInstallation(id: id)
            await validator.finish()
            await old.value
            #expect(quickOwner.explicitModelReadiness[choice.id] == .available)
            #expect(quickOwner.explicitModelIssues[choice.id] == nil)
            #expect(!quickOwner.explicitModelChecking.contains(choice.id))
        }
        canvasOwner.refreshWorkflowModels()
        #expect(controller.modelChoices.contains { $0.id == choice.id })
        #expect(canvasOwner.workflow === controller && controller.graph == graph && controller.selectedNodeID == selected)
        #expect(quick.draft == expectedDraft)
        #expect(await engine.submissions == 0)
        #expect(await library.snapshot().records.first?.activeLeaseCount == 0)
        try await library.remove(id)
        quickOwner.observeModelAvailability(await library.snapshot())
        #expect(quickOwner.explicitModelReadiness[choice.id] == .unavailable)
        #expect(quick.draft == expectedDraft && controller.graph == graph)
        #expect(try Data(contentsOf: model.appendingPathComponent("weights.bin")) == bytes)
        try await quick.flush()
        #expect(await quickOwner.requestClose())
        #expect(await canvasOwner.requestClose())
        try await library.shutdown()
    }
}


extension WorkflowModelReadinessTests {
    @Test func r51ImageReselectionKeepsDistinctLeaseIdentities() async throws {
        try await withColdFixture(indexed: true) { fixture in
            let owner = await fixture.owner(at: "r51-reselection")
            let identity = fixture.identity
            let first = try #require(owner.workflowInstallationID(for: identity))
            let second = try await r51RegisterCopy(in: fixture)
            try #require(first != second)
            owner.observeModelAvailability(await fixture.library.snapshot())
            try #require(await owner.verifyPictureTarget(identity))
            let original = try await fixture.library.acquire(first)
            let a = original.reference
            await fixture.library.release(original)
            #expect(a.installationID == first.rawValue)

            _ = try await owner.selectWorkflowInstallation(id: second)
            try #require(await owner.verifyPictureTarget(identity))
            let current = try #require(owner.workflowInstallationID(for: identity))
            try #require(current == second)
            let selected = try await fixture.library.acquire(current)
            let b = selected.reference
            await fixture.library.release(selected)
            #expect(b.installationID == second.rawValue)
            #expect(a.revision == b.revision)
            #expect(a.installationID != b.installationID)
            #expect(await fixture.library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            #expect(await owner.requestClose())
        }
    }

    @Test func unrelatedUnavailableInstallationCannotCancelAnotherAdmission() async throws {
        try await withColdFixture { fixture in
            let owner = await fixture.owner(at: "unrelated-notification")
            try WorkflowModelBookmarks(settings: fixture.settings).rememberInstallation(identity: "image:unrelated-missing", id: ModelID())
            owner.refreshWorkflowModels()
            await fixture.validator.arm(fail: false)
            let check = Task { await owner.checkExplicitModelReadiness(for: [fixture.identity]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await fixture.validator.waiting), ContinuousClock.now < deadline { await Task.yield() }
            try #require(await fixture.validator.waiting)
            let snapshot = await fixture.library.snapshot()
            owner.observeModelAvailability(snapshot)
            owner.observeModelAvailability(snapshot)
            await fixture.validator.finish(); await check.value
            #expect(owner.explicitModelReadiness[fixture.identity] == .available)
            #expect(owner.explicitModelReadiness["image:unrelated-missing"] == .unavailable)
            #expect(await fixture.validator.calls == 1)
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }
}

extension WorkflowModelReadinessTests {
    @Test func r51QuickChecksSelectedCopyWithDirectoryOnlyAdapter() async throws {
        let other = try #require(KleinRegistration.all.first { $0.offered && !$0.q8 })
        try await withColdFixture(indexed: true, secondKlein: other) { fixture in
            let operation = "d.image.generate"
            let first = try await r51RegisterCopy(in: fixture, name: "r51-a", catalogID: other.id)
            let second = try await r51RegisterCopy(in: fixture, name: "r51-b", catalogID: other.id)
            try #require(first != second)
            let library = fixture.library
            let validatedB = ReadinessValidator()
            let installed = try #require(DeclaredModel.supplied.first { $0.id == other.id })
            #expect(installed.executionRevision == other.revision)
            let adapter = WorkflowModelAdapter(kind: .image, modelRevision: other.revision,
                operationID: operation, title: other.title, backendID: installed.engine.id,
                imageRecipe: .klein(capability: .scalableKlein4B),
                validateModel: { url in
                    if url.lastPathComponent == "r51-b" {
                        let during = await library.snapshot()
                        #expect(during.records.first { $0.id == first }?.activeLeaseCount == 0)
                        #expect(during.records.contains { $0.id == second && $0.activeLeaseCount > 0 })
                        try await validatedB.validate()
                    }
                    return ModelReference(directory: url, revision: other.revision)
                })
            try WorkflowModelBookmarks(settings: fixture.settings)
                .rememberInstallation(identity: adapter.identity, id: first)
            let owner = await fixture.owner(at: "r51-quick", adapters: [adapter])
            await owner.enableProjectQuick()
            let quick = try #require(owner.projectQuick)
            owner.observeModelAvailability(await fixture.library.snapshot(), demanded: [])
            try #require(owner.workflowInstallationID(for: adapter.identity) == first)
            var node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
            node.parameters["promptText"] = .text("r51")
            node.parameters["width"] = .integer(768)
            let original = await owner.verifiedQuickInstallations(for: node, isCurrent: { true })
            try #require(original == [:]) // Both copies are runnable. Never auto-pick.

            #expect(await validatedB.calls == 0)
            _ = try await owner.selectWorkflowInstallation(id: second)
            #expect(await validatedB.calls > 0)
            let result = await owner.verifiedQuickInstallations(for: node, isCurrent: { true })
            let verified = try #require(result)
            #expect(verified == [:])
            let id = try #require(owner.workflowInstallationID(for: adapter.identity))
            let lease = try await library.acquire(id)
            #expect(lease.reference.installationID == second.rawValue)
            await library.release(lease)
            try #require(quick.select(operationID: operation, modelID: adapter.identity))
            let draft = try #require(quick.draft)
            quick.setParameter("promptText", value: .text("r51"), draftID: draft.id)
            #expect(quick.canStart)
            #expect(quick.draft?.node.parameters["modelID"] == .text(adapter.identity))
            // The fixture engine intentionally throws after capturing the request.
            quick.start()
            await quick.waitForCompletion()
            let run = try #require(quick.state.runs.last)
            #expect(run.installationID == second.rawValue)
            #expect(await fixture.engine.lastModel?.installationID == second.rawValue)
            let capturedNode = run.draft.node
            let graph = WorkflowGraph(nodes: [capturedNode])
            let plan = try WorkflowPlanCompiler().compile(graph)
            let fromA = try await library.acquire(first)
            let old = ModelReference(directory: fromA.reference.directory, revision: fromA.reference.revision)
            await library.release(fromA)
            let current = try #require(await fixture.engine.lastModel)
            let legacyB = ModelReference(directory: current.directory, revision: current.revision)
            let mismatch = "workflow.issue.modelIdentityMismatch"
            for (id, previous, expected) in [(first.rawValue, nil, mismatch),
                                             (nil, nil, "modelManagement.multipleFiles"),
                                             (nil, old, mismatch),
                                             (nil, legacyB, nil),
                                             (second.rawValue, nil, nil)] as [(UUID?, ModelReference?, String?)] {
                let before = await fixture.engine.submissions
                let service = try owner.makeExplicitOperationServices()
                var checkpoint = WorkflowPlanCheckpoint(plan: plan)
                if let id { checkpoint.installationIDs = [adapter.identity: id] }
                if let previous {
                    var step = WorkflowStepRun(node: capturedNode, signature: "old")
                    step.executionRecords = [InferenceExecutionRecord(
                        request: .init(model: previous, input: .text(.init(prompt: "context"))),
                        backend: .init(id: "fixture", version: "1", capabilities: [.imageGeneration]), budget: 128)]
                    checkpoint.records = [.init(address: .init(runID: checkpoint.runID), step: step)]
                    var retry = WorkflowPlanCheckpoint(plan: plan)
                    retry.retainRetryBindings(from: checkpoint, steps: [step])
                    let data = try JSONEncoder().encode(retry)
                    checkpoint = try JSONDecoder().decode(WorkflowPlanCheckpoint.self, from: data)
                    #expect(checkpoint.records.isEmpty)
                    #expect(checkpoint.legacyModelReferences?[adapter.identity] == [previous])
                }
                try service.beginPlan(checkpoint: checkpoint)
                var cause: String?
                do {
                    _ = try await service.executeCall(.init(node: capturedNode, stepID: UUID(), inputs: [:], graphID: graph.id))
                } catch {
                    cause = DIssue.presentation(for: error)?.arguments?["causeCode"]
                }
                await service.finish()
                if let expected { #expect(cause == expected) }
                #expect(await fixture.engine.submissions == before + (expected == nil ? 1 : 0))
                #expect(await library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            }
            let count = await fixture.engine.submissions
            try #require(count > 0 && quick.canRetry(run))
            _ = try await owner.selectWorkflowInstallation(id: first)
            quick.retryAttempt(run.id)
            await quick.waitForCompletion()
            let retry = try #require(quick.state.runs.last)
            #expect(retry.retryOf == run.id && retry.installationID == second.rawValue)
            #expect(retry.status == .failed)
            #expect(await fixture.engine.submissions == count)
            #expect(await fixture.library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            #expect(await owner.requestClose())
        }
    }

    @Test func r51CanvasRejectsCapturedChoiceAfterInstallationSwitch() async throws {
        try await withColdFixture(indexed: true) { fixture in
            let operation = "d.image.generate"
            let owner = await fixture.owner(at: "r51-canvas")
            let first = try #require(owner.workflowInstallationID(for: fixture.identity))
            let second = try await r51RegisterCopy(in: fixture)
            owner.observeModelAvailability(await fixture.library.snapshot())
            try #require(await owner.preferWorkflowModel(fixture.identity, operation: operation))
            await owner.openWorkflow()
            let canvas = try #require(owner.workflow)
            canvas.addNode(operationID: operation)
            try await canvas.saveExplicitEdits()
            let node = try #require(canvas.selectedNode)
            let target = try #require(canvas.modelSelectionTarget(nodeID: node.id))
            let captured = try #require(canvas.modelSelection(for: node))
            try #require(captured.installation == first)
            _ = try canvas.validateAutomaticModel(captured, for: target)

            _ = try await owner.selectWorkflowInstallation(id: second)
            owner.observeModelAvailability(await fixture.library.snapshot())
            let current = try #require(canvas.modelSelection(for: node))
            try #require(current.installation == second)
            // The graph, operation, preference and target have not changed.
            _ = try canvas.validateAutomaticModel(current, for: target)
            #expect(throws: DIssue.self) {
                _ = try canvas.validateAutomaticModel(captured, for: target)
            }
            #expect(await fixture.engine.submissions == 0)
            #expect(await fixture.library.snapshot().records.allSatisfy { $0.activeLeaseCount == 0 })
            #expect(await owner.requestClose())
        }
    }

    private func r51RegisterCopy(in fixture: ColdFixture, name: String = "r51-second",
                                 catalogID: String = ModelCatalog.flux2ID) async throws -> ModelID {
        let directory = fixture.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try fixture.bytes.write(to: directory.appendingPathComponent("weights.bin"))
        return try await fixture.library.registerExisting(at: directory, catalogID: catalogID)
    }
}

extension WorkflowModelReadinessTests {
    @Test(arguments: ["empty", "one", "two", "stale"])
    func r52PictureSelectionPreservesInstallationAndDraft(_ scenario: String) async throws {
        try await withColdFixture(indexed: true) { fixture in
            let owner = await fixture.owner(at: "picture")
            await owner.enableProjectQuick()
            let quick = try #require(owner.projectQuick)
            let id = fixture.identity, op = "d.image.generate"
            let first = try #require(owner.workflowInstallationID(for: id))
            let second = scenario == "two" ? try await r51RegisterCopy(in: fixture) : nil
            owner.observeModelAvailability(await fixture.library.snapshot(), demanded: [])
            if scenario == "empty" {
                try FileManager.default.moveItem(at: fixture.model, to: fixture.root.appendingPathComponent("offline"))
            }
            quick.selectCategory(.image)
            let old = quick.state.drafts
            let matches = await owner.verifiedPictureInstallations(prompt: "**answer**", isCurrent: { scenario != "stale" })
            #expect(quick.state.drafts == old)
            if scenario == "stale" { #expect(matches == nil) }
            else if scenario == "one" {
                #expect(matches == [id: first])
                #expect(owner.workflowSelection(operation: op, manual: id).installation == first)
            }
            else { #expect(matches == [:]) }
            if scenario == "one" || scenario == "two" {
                var commit: (@MainActor () -> Bool)?
                if let second {
                    _ = try await owner.selectWorkflowInstallation(id: second) { choice in
                        commit = try quick.prepareImageTransfer("**answer**", operationID: op, modelID: choice.id, installation: second)
                    }
                } else {
                    commit = try quick.prepareImageTransfer("**answer**", operationID: op, modelID: id, installation: first)
                }
                try await quick.flush()
                try #require(commit?() == true)
                #expect(commit?() == false)
                #expect(quick.lastImageTransfer?.installationID == (second ?? first))
                #expect(quick.lastImageTransfer?.created == true)
                #expect(quick.state.drafts.count == old.count + 1)
                #expect(quick.draft?.node.parameters["promptText"] == .text("**answer**"))
                #expect(quick.lastImageTransfer?.savePending == true)
                try await quick.flush()
                #expect(quick.lastImageTransfer?.savePending == false)
            }
            #expect(await fixture.engine.submissions == 0)
            #expect(await owner.requestClose())
        }
    }
}
