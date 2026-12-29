import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("ACE shared recipe and Store boundary")
struct WorkflowACEContractTests {
    @Test func legacyOutputsAreIndependentOfInstalledEngines() throws {
        // Historical inputs stay in this fixture even if a live row is withdrawn.
        let cases: [(String, EngineTask, String)] = [
            ("ace-step-1.5-xl-sft-f32-no-lm", .music, "d06de46b4622f781cf07f4a013a67d591ca52819"),
            ("local-ltx-2.3-dev-bf16-full-v1", .video, "ltx-2.3-dev-bf16-full-v1@cfc837526e56abf8657823a0ae192eec3a40177d"),
            ("local-ltx-2.3-dev-q8-gemma3-q4-test-v1", .video, "ltx-2.3-dev-q8-gemma3-q4-test-v1@6671a7572a530862d1d60ce393b5d93491e3f76b"),
            ("ltx-2.5-bf16", .video, "ltx-2.5-dev-bf16-full-v1@e378b7e1b50fcb1795fce74219b40bb0b1ede1e2"),
            ("minimax-h3-fl2va-bf16", .video, "minimax-h3-fl2va-bf16-full-v1@42ed227ee7df40d41602854ae760620d6eb651fe"),
            ("mrt2-small-export-v1", .music, "010aa0dcb0dfd27b24f0ad07b4dad63e8f9521cc"),
            ("qixuan-2.7.0-bigvgan", .music, "fe8ee7c95883d327a2b7facbbe832a7a53e1344918dc791ca83fc23b08034110"),
            ("qwen3-tts-12hz-0.6b-customvoice", .speech, "85e237c12c027371202489a0ec509ded67b5e4b5"),
            ("stable-audio-medium", .music, "da6edc54ddba10bfd79a077102ded687f80e882b"),
            ("stable-audio-small-music", .music, "da6edc54ddba10bfd79a077102ded687f80e882b"),
            ("stable-audio-small-sfx", .music, "da6edc54ddba10bfd79a077102ded687f80e882b"),
            ("wan21-t2v-1.3b-bf16", .video, "37ec512624d61f7aa208f7ea8140a131f93afc9a"),
        ]
        for (id, task, revision) in cases {
            let frozen = try #require(LegacyMediaContract.output(modelID: id, revision: revision, task: task))
            #expect(frozen.modelID == id && frozen.task == task)
            if case .video = task {
                #expect(LegacyMediaContract.video(revision: revision) == frozen)
            }
            if let spec = DeclaredModel.supplied.first(where: { $0.id == id && $0.executionRevision == revision }),
               let row = spec.tasks.first(where: { $0.task == task }) {
                if case .int(let clock)? = spec.engine.config["frameRate"] {
                    #expect(frozen.frameRate == clock)
                } else { #expect(frozen.frameRate == nil) }
                #expect(frozen.output == row.output)
                #expect(frozen.requiresFrames == row.parameters.contains { $0.id == "durationFrames" })
            }
        }
        #expect(LegacyMediaContract.video(revision: "unknown") == nil)
    }

    @Test func lyricsReferencesAndEditClocksRemainDistinct() throws {
        var node = WorkflowACEOperation.operation.definition.makeNode()
        let style = AudioSourceReference(url: URL(fileURLWithPath: "/fixture/style.wav"),
            sha256: String(repeating: "a", count: 64), frameCount: 96_000, sampleRate: 48_000, channels: 2)
        let source = AudioSourceReference(url: URL(fileURLWithPath: "/fixture/source.wav"),
            sha256: String(repeating: "b", count: 64), frameCount: 480_001, sampleRate: 48_000, channels: 2)
        #expect(throws: DIssue.self) {
            try WorkflowACEOperation.request(node: node, prompt: "piano", lyrics: "不能丢弃", reference: style, source: nil)
        }
        node.parameters["vocal"] = .text("lyrics")
        node.parameters["language"] = .text("zh")
        node.parameters["mode"] = .text("repaint")
        node.parameters["startFrame"] = .integer(48_001)
        node.parameters["endFrame"] = .integer(96_001)
        node.parameters["bpm"] = .integer(93)
        node.parameters["keyScale"] = .text("C minor")
        node.parameters["meter"] = .text("3")
        let request = try WorkflowACEOperation.request(node: node, prompt: "完整描述 🎵", lyrics: "保留歌词",
                                                       reference: style, source: source)
        #expect(request.prompt == "完整描述 🎵")
        #expect(request.ace?.vocal == .lyrics(text: "保留歌词", language: "zh"))
        #expect(request.ace?.referenceAudio == style && request.source == source)
        #expect(request.durationSeconds == Double(source.frameCount) / 48_000)
        #expect(request.editRegion == .init(startFrame: 48_001, endFrame: 96_001))
        #expect(request.ace?.bpm == 93 && request.ace?.timeSignature == .three)
        #expect(throws: DIssue.self) {
            try WorkflowACEOperation.request(node: node, prompt: "piano", lyrics: "歌词", reference: style, source: nil)
        }
    }

    @MainActor @Test func installedDeliveryUsesActualClockAndPinnedCopy() async throws {
        let spec = try #require(DeclaredModel.supplied.first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        let entry = try #require(ModelCatalog.publicInventory.first { $0.id == spec.id })
        let op = try #require(entry.workflowProfileID)
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
        let url = root.appendingPathComponent(UUID().uuidString + ".dproject")
        let store = try await ProjectStore.create(at: url, name: "music")
        let directory = store.artifactDirectory
        let call = try spec.invocation(for: .music, inputs: ["prompt": [.text("piano")]],
            parameters: ["duration": .number(0.1), "seed": .number(42)], outputDirectory: directory)
        let media = WorkbenchSession.MediaBinding(backendID: spec.engine.id, project: { _ in call })
        let host = WorkbenchSession(engine: WorkflowFixtureEngine(directory: directory), backendID: "fixture",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {},
            validateModel: { _ in }, mediaBindings: [spec.id: media])
        let selected = ModelID(), copy = ModelID()
        let source = ModelReference(directory: root, revision: spec.executionRevision, installationID: selected.rawValue)
        let binding = try WorkflowModelBinding(identity: #require(entry.workflowIdentity), reference: source,
            backendID: spec.engine.id, installationID: selected, operationID: op)
        let typed = try InferenceRequest.freeze(id: UUID(), model: source,
            input: .audio(.init(operation: .generate, prompt: "piano", durationSeconds: 0.1, seed: 42, ace: .init())),
            memoryBudgetBytes: 12_884_901_888, loadingSelection: .automatic)
        let session = host.borrowed(artifactStore: store)
        let track = AudioSourceReference(url: root.appendingPathComponent("track.wav"),
            sha256: String(repeating: "b", count: 64), frameCount: 480_000, sampleRate: 48_000, channels: 2)
        let variation = try InferenceRequest.freeze(id: UUID(), model: source,
            input: .audio(.init(operation: .variation, prompt: "piano", durationSeconds: 10, seed: 42,
                ace: .init(editOptions: .cover(audioCoverStrength: 0.5, noiseStrength: 0.5)), source: track)))
        #expect(throws: InferenceFailure.self) {
            try binding.installedMedia(variation, in: session, operation: op, root: directory)
        }
        let frozen = try binding.installedMedia(typed, in: session, operation: op, root: directory)
        guard case .declared(let made) = frozen.input else { Issue.record("Missing declaration"); return }
        #expect(made.seed == 42 && frozen.model == source && frozen.id == typed.id)
        #expect(frozen.memoryBudgetBytes == typed.memoryBudgetBytes && frozen.loadingSelection == .automatic)
        #expect(made.outputDirectory.deletingLastPathComponent().path == directory.path)
        #expect(ProjectFiles.taskOwner(made.outputDirectory.lastPathComponent) == typed.id)
        #expect(throws: (any Error).self) { try binding.installedMedia(typed, in: session, operation: op, root: root) }
        #expect(throws: (any Error).self) { try binding.installedMedia(typed, in: session, operation: "other", root: directory) }

        var execution = InferenceExecutionRecord(request: frozen,
            backend: .init(id: spec.engine.id, version: "fixture", capabilities: [.audioGeneration]), budget: 12_884_901_888)
        execution.state = .completed
        execution.executionStarted = true
        execution.method = .layered
        execution.executionModel = .init(directory: url, revision: spec.executionRevision, installationID: copy.rawValue)
        #expect(throws: QuickRecipeFailure.self) { try QuickRecipeInstallation.execution(for: frozen, in: [execution]) }
        execution.preparationIdentity = "fixture preparation"
        #expect(throws: QuickRecipeFailure.self) { try QuickRecipeInstallation.execution(for: frozen, in: [execution]) }
        let manual = try frozen.lowMemoryRequest(method: .layered)
        let explicit = try InferenceRequest.freeze(id: manual.id, model: source, input: manual.input)
        var manualRecord = InferenceExecutionRecord(request: explicit, backend: execution.backend, budget: execution.budget)
        manualRecord.state = .completed
        manualRecord.executionStarted = true
        manualRecord.preparationIdentity = execution.preparationIdentity
        manualRecord.executionModel = execution.executionModel
        #expect(manualRecord.executionModelIdentityToken == nil)
        #expect(try QuickRecipeInstallation.execution(for: explicit, in: [manualRecord]) == copy.rawValue)
        manualRecord.method = nil
        #expect(throws: QuickRecipeFailure.self) { try QuickRecipeInstallation.execution(for: explicit, in: [manualRecord]) }
        execution.executionModelIdentityToken = "fixture execution"
        #expect(try QuickRecipeInstallation.execution(for: frozen, in: [execution]) == copy.rawValue)
        #expect(try QuickRecipeInstallation.execution(for: frozen, in: []) == selected.rawValue)
        execution.executionModel = .init(directory: url, revision: "wrong", installationID: copy.rawValue)
        #expect(throws: QuickRecipeFailure.self) { try QuickRecipeInstallation.execution(for: frozen, in: [execution]) }

        let bytes = wave(frames: 4864), details = receipt(requested: 4800, delivered: 4864)
        for key in ["profile", "requestedFrames", "shortfallFrames", "tailPaddingFrames", "deliveredFrames"] {
            var bad = details
            bad[key] = "42"
            do {
                _ = try await store.publishWorkflowAsset(data: bytes, mediaType: "audio/wav", name: "bad",
                    operationID: op, request: frozen, details: bad)
                Issue.record("Incorrect clock published: \(key)")
            } catch {}
        }
        #expect(await store.snapshot().assets.isEmpty)
        var invalid = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(made)) as? [String: Any])
        var params = try #require(invalid["parameters"] as? [String: Any])
        params["duration"] = nil
        invalid["parameters"] = params
        let missing = try JSONDecoder().decode(EngineInvocation.self, from: JSONSerialization.data(withJSONObject: invalid))
        #expect(throws: (any Error).self) {
            try ProjectFiles.reportedFrames(for: frozen.replacingInput(.declared(missing)), details: details)
        }
        let saved = try await store.publishWorkflowAsset(data: bytes, mediaType: "audio/wav", name: "good",
            operationID: op, request: frozen, details: details)
        try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(try await reopened.workflowData(saved.record.reference) == bytes)
        #expect(try await reopened.workflowState().archive?.assets.first?.request == frozen)
        var legacy = saved.record
        let receipt = try #require(legacy.mediaOutput)
        legacy.mediaOutput = nil
        #expect(try legacy.recordedOutput == receipt)
        let altered = WorkflowMediaOutput(modelID: receipt.modelID, task: receipt.task, output: [:],
                                          frameRate: receipt.frameRate, requiresFrames: receipt.requiresFrames)
        #expect(try !legacy.matchesPublishedMedia(frozen, output: altered))
        legacy.mediaOutput = altered
        #expect(throws: (any Error).self) { try legacy.recordedOutput }
        await #expect(throws: (any Error).self) {
            try await reopened.publishWorkflowAsset(data: bytes, mediaType: "audio/wav", name: "bad",
                operationID: op, request: frozen.replacingInput(.declared(missing)), details: details,
                assetID: saved.record.reference.assetID)
        }
        #expect(LegacyMediaContract.output(modelID: spec.id, revision: "unknown", task: .music) == nil)
        #expect(LegacyMediaContract.output(modelID: spec.id, revision: spec.executionRevision, task: .speech) == nil)
        try await reopened.close()
    }

    @Test(arguments: [false, true]) func actualOutputLengthIsSavedAndCheckedOnReopen(long: Bool) async throws {
        let parent = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
        let url = parent.appendingPathComponent("ace-store-" + UUID().uuidString + ".dproject")
        let store = try await ProjectStore.create(at: url, name: "ACE CPU fixture")
        let duration = long ? 380.0 : 0.1
        let requested = Int64(duration * 48_000), delivered = long ? 381 * 48_000 : 4_864
        let bytes = wave(frames: delivered)
        let request = InferenceRequest(model: .init(directory: parent, revision: "fixture"),
            input: .audio(.init(operation: .generate, prompt: "piano", durationSeconds: duration, seed: 42, ace: .init())))
        let details = receipt(requested: requested, delivered: Int64(delivered))
        var falseClaim = details; falseClaim["deliveredFrames"] = "4800"
        do {
            _ = try await store.publishWorkflowAsset(data: bytes, mediaType: "audio/wav",
                name: "bad", operationID: WorkflowModelRoutes.ace, request: request, details: falseClaim)
            Issue.record("False delivered length published")
        } catch {}
        #expect(await store.snapshot().assets.isEmpty)
        let result = try await store.publishWorkflowAsset(data: bytes, mediaType: "audio/wav",
            name: "tail retained", operationID: WorkflowModelRoutes.ace, request: request, details: details)
        #expect(result.asset.metadata.audio?.format.frameCount == Int64(delivered))
        let playbackPolicy = try await store.workflowAudioPlaybackPolicy(result.record.reference)
        let (playbackURL, _) = try await store.workflowMedia(result.record.reference)
        #expect(try AudioMediaInspector.inspect(at: playbackURL, policy: playbackPolicy).format.frameCount == Int64(delivered))
        if long {
            let (media, _) = try await store.workflowMedia(result.record.reference)
            #expect(throws: (any Error).self) { try AudioMediaInspector.inspect(at: media, policy: .generated) }
        }
        try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(try await reopened.workflowData(result.record.reference) == bytes)
        #expect(try await reopened.workflowState().archive?.assets.first?.metadata == details)
        try await reopened.close()
    }

    @Test func longFloatAudioUsesRealImportEntryAndReopens() async throws {
        let parent = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
        let root = parent.appendingPathComponent("ace-import-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("200-seconds.wav")
        let bytes = wave(frames: 200 * 48_000)
        #expect(bytes.count > 64 * 1_024 * 1_024)
        try bytes.write(to: source, options: .withoutOverwriting)
        let project = root.appendingPathComponent("import.dproject")
        let store = try await ProjectStore.create(at: project, name: "ACE import fixture")
        let imported = try await store.importWorkflowMediaFile(at: source)
        #expect(imported.asset.metadata.audio?.format.frameCount == Int64(200 * 48_000))
        let policy = try await store.workflowAudioPlaybackPolicy(imported.record.reference)
        let (playbackURL, _) = try await store.workflowMedia(imported.record.reference)
        #expect(try AudioMediaInspector.inspect(at: playbackURL, policy: policy).format.frameCount == 200 * 48_000)
        try await store.close()
        let reopened = try await ProjectStore.open(at: project)
        #expect(try await reopened.workflowData(imported.record.reference) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
        try await reopened.close()
    }

    private func receipt(requested: Int64, delivered: Int64) -> [String: String] {
        ["profile": ACERequest.fixedProfile, "requestedFrames": String(requested),
         "effectiveFrames": String(requested), "deliveredFrames": String(delivered),
         "tailPaddingFrames": String(max(0, delivered - requested)), "shortfallFrames": String(max(0, requested - delivered))]
    }
    private func wave(frames: Int) -> Data {
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        text("RIFF"); number(UInt32(36 + frames * 8)); text("WAVEfmt "); number(UInt32(16))
        number(UInt16(3)); number(UInt16(2)); number(UInt32(48_000)); number(UInt32(384_000))
        number(UInt16(8)); number(UInt16(32)); text("data"); number(UInt32(frames * 8))
        data.append(Data(repeating: 0, count: frames * 8)); return data
    }
}
