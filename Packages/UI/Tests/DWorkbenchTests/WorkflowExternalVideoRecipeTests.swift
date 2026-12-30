import DTestSupport
import CryptoKit
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("External video node recipes")
struct WorkflowExternalVideoRecipeTests {
    @MainActor @Test func configuredVideoOwnersPinEachProfileAndRejectAChangedBackend() throws {
        let root = URL(fileURLWithPath: "/owned.dproject/Tasks", isDirectory: true)
        for profile in ExternalVideoExecutionProfile.allCases {
            let recipe = WorkflowVideoRecipe(profile: profile)
            let row = try #require(ModelCatalog.publicInventory.first { $0.workflowProfileID == recipe.operationID })
            let spec = try #require(row.availableDeclaration)
            var node = try #require(WorkflowRegistry.standard.operation(recipe.operationID)?.definition).makeNode()
            node.parameters["memoryStrategySelection"] = .text("fixed")
            node.parameters["streamWeights"] = .flag(true)
            let video = try recipe.request(node: node, prompt: "motion", seed: 42)
            let id = ModelID()
            let source = ModelReference(directory: root, revision: profile.modelIdentity, installationID: id.rawValue)
            let binding = try WorkflowModelBinding(identity: #require(row.workflowIdentity), reference: source,
                backendID: profile.backendID, installationID: id, operationID: recipe.operationID, videoRecipe: recipe)
            let input = try InferenceRequest.freeze(id: UUID(), model: source, input: .video(video))
            let call = try spec.invocation(for: .video, inputs: ["prompt": [.text(video.prompt)]],
                parameters: ["seed": .number(42)], method: .streaming, outputDirectory: root)
            @MainActor func host(_ id: String, _ substitution: EngineInvocation? = nil) -> WorkbenchSession {
                WorkbenchSession(engine: WorkflowFixtureEngine(directory: root), backendID: "fixture",
                    status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {},
                    validateModel: { _ in }, mediaBindings: [spec.id: .init(backendID: id, project: { _ in substitution ?? call })])
            }
            #expect(throws: (any Error).self) {
                try binding.installedMedia(input, in: host("wrong"), operation: recipe.operationID, root: root)
            }
            for (prompt, seed) in [("changed", 42), ("motion", 43)] {
                let other = try spec.invocation(for: .video, inputs: ["prompt": [.text(prompt)]],
                    parameters: ["seed": .number(Decimal(seed))], method: .streaming, outputDirectory: root)
                #expect(throws: InferenceFailure.self) {
                    try binding.installedMedia(input, in: host(profile.backendID, other), operation: recipe.operationID, root: root)
                }
            }
            let frame = VideoFrameReference(url: root.appendingPathComponent("source.png"), width: video.width,
                height: video.height, byteCount: 100, contentSHA256: String(repeating: "a", count: 64))
            let conditioned = try recipe.request(node: node, prompt: "motion", seed: 42, firstFrame: frame)
            let conditionedInput = try InferenceRequest.freeze(id: UUID(), model: source, input: .video(conditioned))
            #expect(throws: InferenceFailure.self) {
                try binding.installedMedia(conditionedInput, in: host(profile.backendID), operation: recipe.operationID, root: root)
            }
            let preserved = try spec.invocation(for: .video,
                inputs: ["prompt": [.text(video.prompt)], "firstFrame": [.frame(frame)]],
                parameters: ["seed": .number(42)], method: .streaming, outputDirectory: root)
            let accepted = try binding.installedMedia(conditionedInput, in: host(profile.backendID, preserved),
                operation: recipe.operationID, root: root)
            guard case .declared(let projection) = accepted.input else { Issue.record("Lost frame"); return }
            #expect(projection.inputs["firstFrame"] == [.frame(frame)])
            let result = try binding.installedMedia(input, in: host(profile.backendID), operation: recipe.operationID, root: root)
            guard case .declared(let projected) = result.input else { Issue.record("Missing motion recipe"); return }
            #expect(projected.matchesMediaOperation(recipe.operationID, revision: profile.modelIdentity))
            #expect(projected.seed == video.seed && projected.prompt == video.prompt && projected.method == .streaming)
            #expect(result.explicitLowMemoryMethod == input.explicitLowMemoryMethod)
            #expect(ProjectFiles.taskOwner(projected.outputDirectory.lastPathComponent) == result.id)
        }
    }

    @Test func registeredNodesFreezeDistinctProfilesAndStreamingDoesNotChangeNumerics() throws {
        let registry = WorkflowRegistry.standard
        var identities = Set<String>()
        for profile in ExternalVideoExecutionProfile.allCases {
            let recipe = WorkflowVideoRecipe(profile: profile)
            let definition = try #require(registry.operation(recipe.operationID)?.definition)
            var node = definition.makeNode()
            try registry.validate(node)
            let prompt = "原文 👩🏽‍🎨 e\u{301} — unchanged"
            node.parameters["memoryStrategySelection"] = .text("fixed")
            let streamed = try recipe.request(node: node, prompt: prompt, seed: 42)
            node.parameters["streamWeights"] = .flag(false)
            let resident = try recipe.request(node: node, prompt: prompt, seed: 42)
            #expect(streamed.prompt == prompt && resident.prompt == prompt)
            #expect(streamed.executionProfile == profile.reference)
            #expect(resident.executionProfile == profile.reference)
            #expect(streamed.width == resident.width && streamed.height == resident.height)
            #expect(streamed.frameCount == resident.frameCount && streamed.steps == resident.steps)
            #expect(streamed.seed == resident.seed && streamed.guidanceScale == resident.guidanceScale)
            #expect(streamed.frameRate == resident.frameRate)
            if profile == .h3BF16Full {
                #expect(streamed.adapterOptions == .h3(streamWeights: true))
                #expect(resident.adapterOptions == .h3(streamWeights: false))
            } else {
                #expect(streamed.adapterOptions == .ltx(streamWeights: true, spatiotemporalGuidance: 0))
                #expect(resident.adapterOptions == .ltx(streamWeights: false, spatiotemporalGuidance: 0))
            }
            #expect(identities.insert(profile.modelIdentity).inserted)
            #expect(definition.fields.contains { $0.id == "streamWeights" })
            #expect(definition.outputs.map(\.kinds) == [[.video]])
        }
    }

    @Test func longerVideoDefaultsDoNotReplaceSavedFrameCounts() throws {
        for profile in ExternalVideoExecutionProfile.allCases {
            let recipe = WorkflowVideoRecipe(profile: profile)
            let definition = try #require(WorkflowRegistry.standard.operation(recipe.operationID)?.definition)
            var node = definition.makeNode()
            let fresh = try recipe.request(node: node, prompt: "same", seed: 42)
            #expect(fresh.frameCount == (profile == .h3BF16Full ? 56 : 49))
            let oldCount = profile == .h3BF16Full ? 22 : 9
            node.parameters["frameCount"] = .integer(oldCount)
            let decoded = try JSONDecoder().decode(WorkflowNode.self, from: JSONEncoder().encode(node))
            let saved = try recipe.request(node: decoded, prompt: "same", seed: 42)
            #expect(saved.frameCount == oldCount)
        }
    }

    @Test func newVideoRecipesFollowGlobalChoiceButFrozenLegacyValuesRemainExplicit() throws {
        for profile in ExternalVideoExecutionProfile.allCases {
            let recipe = WorkflowVideoRecipe(profile: profile)
            let definition = try #require(WorkflowRegistry.standard.operation(recipe.operationID)?.definition)
            var node = definition.makeNode()
            #expect(node.parameters["memoryStrategySelection"]?.string == "automatic")
            let normal = try recipe.request(node: node, prompt: "same prompt", seed: 42)
            let model = ModelReference(directory: URL(fileURLWithPath: "/fixture"), revision: profile.modelIdentity)
            let request = InferenceRequest(model: model, input: .video(normal), loadingSelection: .automatic)
            #expect(request.explicitLowMemoryMethod == nil)
            let low = try request.lowMemoryRequest(method: .streaming)
            #expect(low.explicitLowMemoryMethod == .streaming)
            // A saved node without the newer selector retains its original boolean.
            // We cannot infer whether that boolean was a historical default or a user edit.
            node.parameters["memoryStrategySelection"] = nil
            try WorkflowRegistry.standard.validate(node)
            let legacy = try recipe.request(node: node, prompt: "same prompt", seed: 42)
            #expect(InferenceRequest(model: model, input: .video(legacy)).explicitLowMemoryMethod == .streaming)
            node.parameters["memoryStrategySelection"] = .text("fixed")
            #expect(try recipe.request(node: node, prompt: "same prompt", seed: 42) == legacy)
            node.parameters["streamWeights"] = .flag(false)
            #expect(try recipe.request(node: node, prompt: "same prompt", seed: 42) == normal)
            node.parameters["memoryStrategySelection"] = nil
            try WorkflowRegistry.standard.validate(node)
            #expect(try recipe.request(node: node, prompt: "same prompt", seed: 42) == normal)
        }
    }

    @Test func invalidAndMissingParametersNeverSubstituteDefaults() throws {
        let registry = WorkflowRegistry.standard
        for profile in ExternalVideoExecutionProfile.allCases {
            let recipe = WorkflowVideoRecipe(profile: profile)
            let definition = try #require(registry.operation(recipe.operationID)?.definition)
            var node = definition.makeNode()
            node.parameters["streamWeights"] = nil
            #expect(throws: (any Error).self) { try recipe.request(node: node, prompt: "p", seed: 42) }
            node = definition.makeNode()
            node.parameters["width"] = .integer(257)
            #expect(throws: (any Error).self) { try registry.validate(node) }
            node = definition.makeNode()
            node.parameters["frameCount"] = .integer(2)
            #expect(throws: (any Error).self) { try registry.validate(node) }
        }
    }

    @Test @MainActor func legacyWanBindingRemainsWithoutAnExternalRecipe() throws {
        let binding = WorkflowModelBinding(identity: "video:wan-fixture",
            reference: .init(directory: URL(fileURLWithPath: "/fixture-only/wan")), backendID: "fixture.wan")
        #expect(binding.videoRecipe == nil)
        let old = try #require(WorkflowRegistry.standard.operation("d.video.generate")?.definition).makeNode()
        #expect(old.parameters["streamWeights"] == nil)
        try WorkflowRegistry.standard.validate(old)
    }
}

private enum VideoAdmissionProbeFailure: Error { case stoppedBeforeModel }
private actor VideoAdmissionProbe: InferenceEngine {
    private(set) var calls: [(InferenceRequest, String)] = []
    private let submitFixture: (@Sendable (InferenceRequest) throws -> InferenceRun)?
    init(submitFixture: (@Sendable (InferenceRequest) throws -> InferenceRun)? = nil) {
        self.submitFixture = submitFixture
    }

    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        calls.append((request, backendID))
        if let submitFixture { return try submitFixture(request) }
        throw VideoAdmissionProbeFailure.stoppedBeforeModel
    }
}

/// Real application service/lease wiring with a non-computing engine boundary.
/// Registration/reopen covers ProjectSession bookmarks with an isolated suite;
/// it does not claim real inference or native GUI.
@Suite("External video application service boundary", .serialized) @MainActor
struct WorkflowExternalVideoServicesTests {
    @Test(arguments: VideoPhotoFixture.allCases)
    func bothFramePortsFreezeVerifiedPhotosAndReleaseTemporaryFiles(_ photo: VideoPhotoFixture) async throws {
        let root = try VideoProjectFixture.root()
        let project = root.appendingPathComponent("frames.dproject")
        let store = try await ProjectStore.create(at: project, name: "Video frames")
        let source = root.appendingPathComponent("photo." + String(photo.mediaType.dropFirst(6)))
        let bytes = try photo.data()
        try bytes.write(to: source, options: .withoutOverwriting)
        let original = try await store.importWorkflowMediaFile(at: source)
        let ref = original.record.reference
        #expect(original.asset.mediaType == photo.mediaType)
        let before = await store.snapshot()
        let engine = VideoAdmissionProbe { request in
            guard case .video(let video) = request.input else { throw ProjectStoreError.invalidTransition }
            let first = try #require(video.firstFrame)
            let last = try #require(video.lastFrame)
            #expect(first.url != last.url)
            for frame in [first, last] {
                try frame.validate()
                let png = try Data(contentsOf: frame.url)
                try photo.check(png)
                #expect(frame.width <= 64 && frame.height <= 64)
                #expect(frame.byteCount == UInt64(png.count))
                let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
                #expect(frame.contentSHA256 == digest && digest != ref.sha256)
            }
            throw VideoAdmissionProbeFailure.stoppedBeforeModel
        }
        let (service, node) = try frameService(store, project: project, engine: engine, profile: .h3BF16Full)
        try service.beginPlan()
        do {
            _ = try await service.executeCall(.init(node: node, stepID: UUID(),
                inputs: ["firstFrame": .asset(ref), "lastFrame": .asset(ref)]))
            Issue.record("Frame probe must stop before inference")
        } catch VideoAdmissionProbeFailure.stoppedBeforeModel {}
        let calls = await engine.calls
        try #require(calls.count == 1 && calls[0].1 == ExternalVideoExecutionProfile.h3BF16Full.backendID)
        guard case .video(let video) = calls[0].0.input else { Issue.record("Missing video"); return }
        for frame in [video.firstFrame, video.lastFrame].compactMap({ $0 }) {
            #expect(!FileManager.default.fileExists(atPath: frame.url.path))
        }
        #expect(try await store.workflowData(ref) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(await store.snapshot().assets == before.assets)

        let stale = WorkflowAssetReference(projectID: ref.projectID, assetID: ref.assetID,
            version: UUID(), kind: .image, sha256: ref.sha256)
        try service.beginPlan()
        do {
            _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: ["firstFrame": .asset(stale)]))
            Issue.record("An unregistered version cannot reach inference")
        } catch is DIssue {}
        #expect(await engine.calls.count == 1)
        try await store.close()
    }

    @Test func photoPublicationChecksDimensionsAndKeepsGenerationLimits() async throws {
        let project = try VideoProjectFixture.root().appendingPathComponent("dimensions.dproject")
        let store = try await ProjectStore.create(at: project, name: "Image validation")
        let data = try VideoPhotoFixture.largeJPEG.data()
        let metadata = MediaMetadata(width: 8064, height: 6048)
        let result = try await store.publishWorkflowAsset(data: data, mediaType: "image/jpeg",
            metadata: metadata, name: "Photo", operationID: "d.image.convert")
        #expect(try await store.workflowData(result.record.reference) == data)
        await #expect(throws: DIssue.self) {
            try await store.publishWorkflowAsset(data: data, mediaType: "image/jpeg",
                metadata: .init(width: 8064, height: 6047), name: "Mismatch", operationID: "d.image.convert")
        }
        for operation in ["d.image.generate", WorkflowModelRoutes.fluxDev] {
            await #expect(throws: DIssue.self) {
                try await store.publishWorkflowAsset(data: data, mediaType: "image/jpeg",
                    metadata: metadata, name: "Generated", operationID: operation)
            }
        }
        try await store.close()
    }

    @Test(arguments: VideoPhotoFixture.allCases)
    func ltxFirstPhotoPublishesConversionAndOriginalIdentity(_ photo: VideoPhotoFixture) async throws {
        let root = try VideoProjectFixture.root()
        let project = root.appendingPathComponent("ltx.dproject")
        let store = try await ProjectStore.create(at: project, name: "LTX frames")
        let source = root.appendingPathComponent("first." + String(photo.mediaType.dropFirst(6)))
        try photo.data().write(to: source, options: .withoutOverwriting)
        let ref = try await store.importWorkflowMediaFile(at: source).record.reference
        let engine = VideoAdmissionProbe { request in
            guard case .video(let video) = request.input else { throw ProjectStoreError.invalidTransition }
            let frame = try #require(video.firstFrame)
            #expect(video.lastFrame == nil)
            try photo.check(Data(contentsOf: frame.url))
            let url = try VideoProjectFixture.output(project: project, runID: request.id)
            try writeAVFixture(to: url, frames: 9, sampleRate: 48_000)
            return InferenceRun(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {},
                outcome: { .completed(.init(artifacts: [.init(url: url, mediaType: "video/mp4")])) })
        }
        let (service, node) = try frameService(store, project: project, engine: engine, profile: .ltx23Q8GemmaQ4)
        try service.beginPlan()
        let result = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: ["firstFrame": .asset(ref)]))
        guard case .outputs(let outputs) = result else { Issue.record("Missing video output"); return }
        let output = try #require(outputs["output"]?.asset)
        try await store.close()
        let reopened = try await ProjectStore.open(at: project)
        let snapshot = try await reopened.assetMetadataSnapshot(id: output.assetID, reference: output)
        let record = try #require(snapshot.record)
        #expect(record.parents == [ref])
        #expect(record.metadata["firstFrame.converted"] == "true")
        #expect(record.metadata["firstFrame.originalSHA256"] == ref.sha256)
        #expect(record.metadata["firstFrame.originalOrientation"] == (photo == .jpeg || photo == .heic ? "6" : "1"))
        #expect(record.metadata["firstFrame.normalizedColorSpace"] == "sRGB-8-bit")
        let request = try #require(record.request)
        guard case .video(let video) = request.input else { Issue.record("Missing request"); return }
        let frame = try #require(video.firstFrame)
        #expect(record.metadata["firstFrame.normalizedSHA256"] == frame.contentSHA256)
        #expect(!FileManager.default.fileExists(atPath: frame.url.path))
        #expect(try await reopened.workflowData(ref) == Data(contentsOf: source))
        try await reopened.close()
    }

    private func frameService(_ store: ProjectStore, project: URL, engine: VideoAdmissionProbe,
                              profile: ExternalVideoExecutionProfile) throws -> (WorkflowServices, WorkflowNode) {
        let session = WorkbenchSession(engine: engine, backendID: "unused.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let recipe = WorkflowVideoRecipe(profile: profile)
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: project, revision: profile.modelIdentity),
                backendID: profile.backendID, videoRecipe: recipe)
        }
        var node = try #require(WorkflowRegistry.standard.operation(recipe.operationID)?.definition).makeNode()
        #expect(node.parameters["promptText"]?.string == "")
        node.parameters["promptText"] = .text("A small boat on a calm lake.")
        node.parameters["modelID"] = .text("video:" + profile.modelIdentity)
        node.parameters["width"] = .integer(64)
        node.parameters["height"] = .integer(64)
        node.parameters["frameCount"] = .integer(profile == .h3BF16Full ? 22 : 9)
        return (service, node)
    }


    @Test func projectRegistrationRestoresExplicitModelAfterReopen() async throws {
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]!)
            .appendingPathComponent("video-registration-" + UUID().uuidString)
        let pack = base.appendingPathComponent("已登记模型")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        let profile = ExternalVideoExecutionProfile.ltx23Q8GemmaQ4
        try JSONEncoder().encode(ExternalVideoModelManifest(profile: profile))
            .write(to: pack.appendingPathComponent(ExternalVideoModelManifest.filename), options: .withoutOverwriting)
        let suite = "D.VideoRegistration." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = VideoAdmissionProbe()
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "unused.image",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in },
                videoAdapters: ExternalVideoExecutionProfile.allCases.map { selected in
                    .init(profile: selected, validateModel: { url in
                        let manifest = try JSONDecoder().decode(ExternalVideoModelManifest.self,
                            from: Data(contentsOf: url.appendingPathComponent(ExternalVideoModelManifest.filename)))
                        try manifest.validate()
                        guard manifest.profile == selected else { throw VideoAdmissionProbeFailure.stoppedBeforeModel }
                        return .init(directory: url, revision: selected.modelIdentity)
                    })
                })
        }, settings: settings)
        let project = base.appendingPathComponent("test.dproject")
        await owner.createProject(at: project)
        let choice = try await owner.registerExplicitModel(at: pack, kind: .video)
        #expect(choice.id == "video:" + profile.modelIdentity)
        #expect(choice.displayName == "LTX 2.3 dev · 8-bit / Gemma 3 4-bit")
        await owner.openWorkflow()
        let controller = try #require(owner.workflow)
        controller.addNode(operationID: WorkflowVideoRecipe(profile: profile).operationID)
        let nodeID = try #require(controller.selectedNodeID)
        controller.setParameter(nodeID: nodeID, key: "modelID", value: .text(choice.id))
        controller.setParameter(nodeID: nodeID, key: "promptText", value: .text("A small boat on a calm lake."))
        await controller.run(target: nodeID, only: true)
        #expect(await engine.calls.count == 1)
        let closed = await owner.requestClose()
        try #require(closed)
        #expect(owner.workflow == nil && owner.currentStore == nil && owner.manifest == nil)
        try WorkflowModelBookmarks(settings: settings).remember(identity: choice.id, kind: .video,
            name: "old-random-pack-directory", bookmark: try #require(WorkflowModelBookmarks(settings: settings).entries().first(where: { $0.identity == choice.id })?.bookmark))
        await owner.openProject(at: project)
        await owner.openWorkflow()
        #expect(owner.explicitModelChoices.first(where: { $0.id == choice.id })?.displayName == "LTX 2.3 dev · 8-bit / Gemma 3 4-bit")
        let reopened = try #require(owner.workflow)
        #expect(reopened !== controller)
        #expect(reopened.graph?.nodes.first(where: { $0.id == nodeID })?.parameters["modelID"] == .text(choice.id))
        await reopened.run(target: nodeID, only: true)
        let calls = await engine.calls
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.1 == profile.backendID && $0.0.model.revision == profile.modelIdentity })
        for (index, call) in calls.enumerated() {
            print("D_VIDEO_REGISTRATION cycle=\(index) actual=\(call.0.model.directory.absoluteString) expected=\(pack.absoluteString)")
            // A restored directory bookmark includes a trailing slash. Compare
            // the complete physical path and inode, not URL spelling.
            let actual = call.0.model.directory.standardizedFileURL.resolvingSymlinksInPath()
            let expected = pack.standardizedFileURL.resolvingSymlinksInPath()
            #expect(actual.path == expected.path)
            let actualFile = try FileManager.default.attributesOfItem(atPath: actual.path)
            let expectedFile = try FileManager.default.attributesOfItem(atPath: expected.path)
            #expect(actualFile[.type] as? FileAttributeType == .typeDirectory)
            #expect(actualFile[.systemNumber] as? NSNumber == expectedFile[.systemNumber] as? NSNumber)
            #expect(actualFile[.systemFileNumber] as? NSNumber == expectedFile[.systemFileNumber] as? NSNumber)
        }
        #expect(await owner.requestClose())
    }
    @Test func cancelledRegistrationAfterFirstMatchDoesNotPersistBookmarkOrChoice() async throws {
        let base = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("cancel-video-registration-" + UUID().uuidString)
        let pack = base.appendingPathComponent("pack")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        try JSONEncoder().encode(ExternalVideoModelManifest(profile: .h3BF16Full))
            .write(to: pack.appendingPathComponent(ExternalVideoModelManifest.filename), options: .withoutOverwriting)
        let suite = "D.CancelVideoRegistration." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = VideoAdmissionProbe()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "unused.image",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in },
                videoAdapters: [
                    .init(profile: .h3BF16Full, validateModel: { url in .init(directory: url, revision: ExternalVideoExecutionProfile.h3BF16Full.modelIdentity) }),
                    .init(profile: .ltx25BF16Full, validateModel: { _ in
                        signal.yield(())
                        try await waitForTestCancellation(within: .seconds(5))
                        throw VideoAdmissionProbeFailure.stoppedBeforeModel
                    })])
        }, settings: settings)
        await owner.createProject(at: base.appendingPathComponent("test.dproject"))
        let registration = Task { @MainActor in
            defer { signal.finish() }
            return try await owner.registerExplicitModel(at: pack, kind: .video)
        }
        var iterator = entered.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        registration.cancel()
        await #expect(throws: CancellationError.self) { try await registration.value }
        #expect(try WorkflowModelBookmarks(settings: settings).entries().isEmpty)
        #expect(owner.explicitModelChoices.isEmpty)
        #expect(await engine.calls.isEmpty)
        #expect(await owner.requestClose())
    }
    @Test func mismatchedRecipeSubmitsNothingAndReleasesInstallation() async throws {
        try await checkBinding(mismatch: true)
    }
    @Test func frozenStreamingRequestUsesSelectedBackendAndFailureProtectsProject() async throws {
        try await checkBinding(mismatch: false)
    }
    private func checkBinding(mismatch: Bool) async throws {
        let path = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]!)
            .appendingPathComponent("video-service-" + UUID().uuidString + ".dproject")
        let store = try await ProjectStore.create(at: path, name: "Video service fixture")
        let before = await store.snapshot()
        let engine = VideoAdmissionProbe()
        let session = WorkbenchSession(engine: engine, backendID: "unrelated.image",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let selected = ExternalVideoExecutionProfile.ltx23Q8GemmaQ4
        let recipe = WorkflowVideoRecipe(profile: mismatch ? .h3BF16Full : selected)
        var acquired = 0, released = 0
        let service = WorkflowServices(store: store, session: session) { kind, identity in
            #expect(kind == .video && identity == "video:" + selected.modelIdentity)
            acquired += 1
            return .init(identity: identity, reference: .init(directory: path, revision: selected.modelIdentity),
                backendID: selected.backendID, videoRecipe: recipe, release: { released += 1 })
        }
        let definition = try #require(WorkflowRegistry.standard.operation(WorkflowVideoRecipe(profile: selected).operationID)?.definition)
        for stream in [true, false] {
            var node = definition.makeNode()
            node.parameters["modelID"] = .text("video:" + selected.modelIdentity)
            node.parameters["memoryStrategySelection"] = .text("fixed")
            node.parameters["streamWeights"] = .flag(stream)
            node.parameters["promptText"] = .text("冻结原文 👩🏽‍🎨")
            try service.beginPlan()
            do {
                _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:]))
                Issue.record("Expected explicit rejection or stopped CPU probe")
            } catch {
                if mismatch { #expect(error is DIssue) }
                else { #expect(error is VideoAdmissionProbeFailure) }
            }
        }
        #expect(acquired == 2 && released == 2)
        let calls = await engine.calls
        if mismatch { #expect(calls.isEmpty) }
        else {
            #expect(calls.count == 2)
            for (index, call) in calls.enumerated() {
                #expect(call.1 == selected.backendID)
                guard case .video(let request) = call.0.input else { Issue.record("Not video"); continue }
                #expect(request.executionProfile == selected.reference)
                #expect(request.prompt == "冻结原文 👩🏽‍🎨")
                #expect(request.adapterOptions == .ltx(streamWeights: index == 0, spatiotemporalGuidance: 0))
            }
        }
        let after = await store.snapshot()
        #expect(after.draft == before.draft && after.assets == before.assets)
        #expect(!service.hasPendingSaves)
        try await store.close()
    }
}
