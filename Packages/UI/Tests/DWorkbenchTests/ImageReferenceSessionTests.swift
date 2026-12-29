import DInference
import DRuntime
import Foundation
import Testing
@testable import DWorkbench

private actor ReferenceSessionBackend: InferenceBackend {
    nonisolated let descriptor = BackendDescriptor(id: "reference-cpu", version: "1", capabilities: [.imageGeneration])
    let fixture: ProjectFixture
    var opened = false
    private(set) var requests: [InferenceRequest] = []
    private(set) var releases = 0
    init(_ fixture: ProjectFixture) { self.fixture = fixture }
    func open() { opened = true }
    func estimate(_ request: InferenceRequest) -> ResourceEstimate { .init(peakBytes: 1) }
    func execute(_ request: InferenceRequest, emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        requests.append(request)
        let deadline = ContinuousClock.now + .seconds(10)
        while !opened {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw InferenceFailure.backendFailed("CPU gate timeout") }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        let png = try fixture.publishPNG(jobID: request.id, size: 512)
        return .init(artifacts: [.init(url: png, mediaType: "image/png")])
    }
    func release() { releases += 1 }
}

private actor ReferenceAdmissionGate: InferenceEngine {
    private var opened = false
    private(set) var requests: [InferenceRequest] = []
    func open() { opened = true }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        requests.append(request)
        let deadline = ContinuousClock.now + .seconds(10)
        while !opened {
            guard ContinuousClock.now < deadline else { throw InferenceFailure.backendFailed("Admission gate timeout") }
            try await Task.sleep(for: .milliseconds(10))
        }
        return .init(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {}, outcome: { .cancelled })
    }
}

@MainActor @Suite("Reference image session snapshots", .serialized)
struct ImageReferenceSessionTests {
    private func subject(_ backend: ReferenceSessionBackend) -> ProjectSession {
        ProjectSession(sessionFactory: { _ in
            let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 100))
            return WorkbenchSession(engine: runtime, backendID: backend.descriptor.id,
                status: { let s = await runtime.snapshot(); return .init(activeRunID: s.activeRunID,
                    phase: s.phase?.rawValue, queuedRunIDs: s.queuedRunIDs) },
                shutdown: { await runtime.shutdown() }, cleanup: {}, validateModel: { _ in },
                imageCapability: .scalableKlein4B)
        }, settings: UserDefaults(suiteName: "D.ImageReferenceTests.\(UUID())")!)
    }
    private func wait(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(15))
        }
    }
    @Test func editingWhileRunningNeverReplacesCapturedReferenceOrLatestDraft() async throws {
        try await withFixture { fixture in
            try await runEditing(fixture)
        }
    }
    private func runEditing(_ fixture: ProjectFixture) async throws {
        let backend = ReferenceSessionBackend(fixture), session = subject(backend)
        await session.createProject(at: fixture.project)
        await session.registerModel(at: fixture.directory)
        let source = try fixture.publishPNG(jobID: UUID(), size: 512)
        await session.importImageReference(at: source, name: "原图", documentID: try #require(session.activeDocumentID), navigationEpoch: session.navigationEpoch)
        let reference = try #require(session.referenceImageAssetID)
        let doc = try #require(session.activeDocumentID)
        session.prompt = "蓝色 中文 e\u{301} 🎨"; session.randomSeed = false; session.seedText = "42"
        await session.generate()
        try await wait { await backend.requests.count == 1 }
        session.prompt = "新的草稿不能被完成回调覆盖"
        await session.setImageReference(nil, documentID: doc, navigationEpoch: session.navigationEpoch)
        await backend.open()
        try await wait { !session.isBusy }
        #expect(session.prompt == "新的草稿不能被完成回调覆盖")
        #expect(session.referenceImageAssetID == nil)
        let job = try #require(session.manifest?.jobs.first)
        #expect(job.documentID == doc && job.imageReferenceAssetID == reference && job.state == .completed)
        guard case .image(let image) = job.request.input else { Issue.record("image input missing"); return }
        #expect(image.referenceImage != nil && image.prompt == "蓝色 中文 e\u{301} 🎨")
        #expect(session.activeDocument?.adoptedAssetID == nil)
        #expect(await backend.releases == 1)
        #expect(await session.cancelAndCloseProject())
        await session.openProject(at: fixture.project)
        #expect(session.prompt == "新的草稿不能被完成回调覆盖")
        #expect(session.referenceImageAssetID == nil)
        #expect(await session.cancelAndCloseProject())
    }
    @Test func staleNavigationAndEmptyModalityCannotChangeReference() async throws {
        try await withFixture { fixture in try await runStaleNavigation(fixture) }
    }
    private func runStaleNavigation(_ fixture: ProjectFixture) async throws {
        let backend = ReferenceSessionBackend(fixture), session = subject(backend)
        await session.createProject(at: fixture.project)
        let source = try fixture.publishPNG(jobID: UUID(), size: 512)
        let doc = try #require(session.activeDocumentID), epoch = session.navigationEpoch
        await session.importImageReference(at: source, name: "原图", documentID: doc, navigationEpoch: epoch)
        let reference = try #require(session.referenceImageAssetID)
        try #require(await session.selectCreatorMode(.video))
        await session.setImageReference(nil, documentID: doc, navigationEpoch: session.navigationEpoch)
        #expect(session.manifest?.documents.first?.draft.referenceImageAssetID == reference)
        #expect(await session.selectDocument(id: doc))
        #expect(session.navigationEpoch != epoch)
        await session.setImageReference(nil, documentID: doc, navigationEpoch: epoch)
        await session.importImageReference(at: source, name: "过期导入", documentID: doc, navigationEpoch: epoch)
        #expect(session.referenceImageAssetID == reference)
        #expect(session.manifest?.assets.count == 1)
        await session.setImageReference(nil, documentID: doc, navigationEpoch: session.navigationEpoch)
        #expect(session.referenceImageAssetID == nil)
        #expect(await session.cancelAndCloseProject())
    }
    @Test func cancellationWhileWaitingForAdmissionDoesNotPrepareOrSubmitReference() async throws {
        try await withFixture { fixture in try await runAdmissionCancellation(fixture) }
    }
    private func runAdmissionCancellation(_ fixture: ProjectFixture) async throws {
        let engine = ReferenceAdmissionGate()
        let session = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "admission.fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in }, imageCapability: .scalableKlein4B)
        }, settings: UserDefaults(suiteName: "D.ReferenceAdmission.\(UUID())")!)
        await session.createProject(at: fixture.project); await session.registerModel(at: fixture.directory)
        let source = try fixture.publishPNG(jobID: UUID(), size: 512)
        let sourceBytes = try Data(contentsOf: source)
        await session.importImageReference(at: source, name: "原图", documentID: try #require(session.activeDocumentID), navigationEpoch: session.navigationEpoch)
        session.prompt = "first"
        let first = Task { await session.generate() }
        try await wait { await engine.requests.count == 1 }
        let firstID = try #require(await engine.requests.first?.id)
        session.prompt = "cancel before prepare"
        let second = Task { await session.generate() }
        try await wait { session.activeJobIDs.count == 2 }
        let secondID = try #require(session.activeJobIDs.first { $0 != firstID })
        await session.cancel(secondID)
        await engine.open()
        await first.value; await second.value
        try await wait { !session.isBusy }
        #expect(await engine.requests.count == 1)
        #expect(session.manifest?.jobs.contains { $0.id == secondID } == false)
        #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("ImageInputs/\(secondID.uuidString)").path))
        #expect(try Data(contentsOf: source) == sourceBytes)
        #expect(session.prompt == "cancel before prepare")
        #expect(session.errorMessage == nil)
        #expect(await session.cancelAndCloseProject())
    }
    @Test func cancellationPreservesOriginalAndNextRequestRuns() async throws {
        try await withFixture { fixture in try await runCancellation(fixture) }
    }
    private func runCancellation(_ fixture: ProjectFixture) async throws {
        let backend = ReferenceSessionBackend(fixture), session = subject(backend)
        await session.createProject(at: fixture.project); await session.registerModel(at: fixture.directory)
        let source = try fixture.publishPNG(jobID: UUID(), size: 512)
        let bytes = try Data(contentsOf: source)
        await session.importImageReference(at: source, name: "保留原图", documentID: try #require(session.activeDocumentID), navigationEpoch: session.navigationEpoch)
        session.prompt = "edit"
        await session.generate()
        try await wait { await backend.requests.count == 1 }
        let id = try #require(session.manifest?.jobs.first?.id)
        await session.cancel(id)
        try await wait { !session.isBusy }
        #expect(session.manifest?.jobs.first?.state == .cancelled)
        #expect(session.manifest?.assets.filter { $0.role == .result }.isEmpty == true)
        #expect(try Data(contentsOf: source) == bytes)
        await backend.open(); await session.generate()
        try await wait { !session.isBusy }
        #expect(session.manifest?.jobs.last?.state == .completed)
        #expect(await backend.releases == 2)
        #expect(await session.cancelAndCloseProject())
    }
}

@Test func declaredDocumentImageRequiresMatchingAuthorityAndRestoresRecipe() async throws {
    try await withFixture { fixture in
        let store = try await ProjectStore.create(at: fixture.project, name: "Image contract")
        let spec = try #require(DeclaredModel.supplied.first { $0.id == "flux2-klein-4b-q8" })
        let reference = ModelReference(directory: fixture.directory, revision: spec.executionRevision, installationID: UUID())
        let profile = ImageExecutionCapability.verified512.profile
        let image = ImageRequest(prompt: "A red teapot", width: 512, height: 512, steps: 4,
                                 guidanceScale: 1, seed: .max, executionProfile: profile, loadingStrategy: .staged)
        let directory = store.artifactDirectory
        let call = try spec.imageInvocation(image, resolved: profile, directory: directory)
        let lease = ModelUsageLease(id: UUID(), modelID: ModelID(), reference: reference)
        #expect(throws: InferenceFailure.self) {
            try lease.installedImage(image, capability: .verified512, spec: spec, directory: directory)
        }
        let request = try InferenceRequest.freeze(model: reference, input: .declared(call), loadingSelection: .automatic)
        #expect(try request.documentInput() == .image(image))
        #expect(throws: ProjectStoreError.self) { try request.documentInput(directory: fixture.directory) }
        for model in [ModelReference(directory: fixture.directory, revision: spec.executionRevision),
                      ModelReference(directory: fixture.directory, revision: "wrong", installationID: reference.installationID)] {
            let wrong = InferenceRequest(model: model, input: .declared(call))
            await #expect(throws: (any Error).self) { try await store.enqueue(request: wrong) }
        }
        #expect(await store.snapshot().jobs.isEmpty)
        _ = try await store.enqueue(request: request)
        let png = try fixture.publishPNG(jobID: request.id, size: 512)
        let saved = try await store.complete(id: request.id, result: .init(artifacts: [.init(url: png, mediaType: "image/png")]))
        try await store.close()
        let cold = try await ProjectStore.open(at: fixture.project)
        let restored = await cold.snapshot()
        #expect(restored.assets == saved.assets && restored.assets.count == 1)
        #expect(restored.jobs.first?.request == request)
        #expect(try restored.jobs.first?.request.documentInput() == .image(image))
        let savedID = try #require(restored.assets.first?.id)
        let data = try await cold.prepareRecipePNG(assetID: savedID, disclosure: .privateArchive)
        let export = fixture.directory.appendingPathComponent("export.png")
        try ProjectStore.publishRecipePNG(data, to: export)
        let (_, inspection) = try ProjectStore.readRecipePNG(at: export)
        let recipe = try #require(inspection.recipe)
        #expect(recipe.prompt == .value(image.prompt))
        #expect(recipe.seed == .value(String(image.seed)))
        #expect(recipe.modelRevision == .value(spec.executionRevision))
        #expect(recipe.runID == request.id && recipe.assetID == savedID)
        try await cold.close()
    }
}
