import DCore
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Declared audio routing")
struct DeclaredAudioRoutingTests {
    @Test func declaredPromptsAcceptLiveConnectionsAndCheckTheCorrectField() throws {
        var exercised = Set<String>()
        for route in DeclaredModel.routes {
            let definition = try route.operation().definition
            var node = definition.makeNode()
            let input = route.schema.inputs["text"] != nil ? "text" : "prompt"
            guard let port = route.schema.inputs[input], port.required || route.task == .text else {
                if route.acceptsScoreSources {
                    #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: []) == nil)
                }
                continue
            }
            let key = route.task == .text ? "task" : input
            #expect(definition.fields.contains { $0.id == key })
            node.parameters[key] = .text("  \n ")
            let missing = WorkflowPromptCheck.issue(for: node, definition: definition, connected: [])
            #expect(missing != nil, "Missing guidance: \(route.id)")
            node.parameters[key] = .text("")
            #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: [input]) == nil)
            #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: ["irrelevant"]) != nil)
            node.parameters[key] = .text("A rainy night")
            #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: []) == nil)
            #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: [input])?.code == "workflow.validation.multipleInputSources")
            if route.ordered {
                node.parameters[key] = .text("")
                node.parameters["messagesJSON"] = .text(#"[{"role":"user","content":"hello"}]"#)
                #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: []) == nil)
                #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: [input])?.code == "workflow.validation.multipleInputSources")
                node.parameters[key] = .text("Second source")
                #expect(WorkflowPromptCheck.issue(for: node, definition: definition, connected: [])?.code == "workflow.validation.multipleInputSources")
            }
            exercised.insert(route.model.id)
        }
        #expect(exercised.isSuperset(of: ["z-image-turbo", "stable-audio-small-sfx", "magenta-realtime-3"]))
    }

    @Test func separateRevisionsAndOriginalFiles() throws {
        let entries = try ModelCatalog.entries().filter { $0.id.hasPrefix("stable-audio-") }
        #expect(entries.count == 3)
        #expect(Set(entries.map(\.revision)).count == 1)
        #expect(Set(entries.compactMap(\.workflowIdentity)).count == 3)
        for row in entries {
            let declaration = try #require(row.availableDeclaration)
            let identity = try #require(row.workflowIdentity)
            #expect(row.matchesExecution(.music, declaration.executionRevision, identity))
            #expect(!row.matchesExecution(.music, "wrong", identity))
            for other in entries where other.id != row.id {
                let otherID = try #require(other.workflowIdentity)
                #expect(!row.matchesExecution(.music, declaration.executionRevision, otherID))
            }
        }
    }

    @Test func editsRequireExactAudioAndKeepInitialFrameZero() throws {
        let source = AudioSourceReference(url: URL(fileURLWithPath: "/isolated/voice.wav"),
            sha256: String(repeating: "a", count: 64), frameCount: 123456, sampleRate: 44100, channels: 2)
        let inputs: [String: [EngineInputValue]] = ["sourceAudio": [.audioSource(source)], "prompt": [.text("sea")]]
        for item in DeclaredModel.routes where item.model.id.hasPrefix("stable-audio-") {
            let definition = try item.operation().definition
            var node = definition.makeNode()
            #expect(node.parameters["mode"] == .text("generate"))
            #expect(DeclaredFieldRules.hides("startFrame", on: node))
            let fields = try item.arguments(node, inputs: [:])
            #expect(fields["startFrame"] == nil)
            #expect(DeclaredFieldRules.frames(seconds: 0.5, rate: source.sampleRate) == 22050)
            #expect(DeclaredFieldRules.frames(seconds: 0.50002, rate: source.sampleRate) == 22051)
            #expect(DeclaredFieldRules.frames(seconds: .infinity, rate: source.sampleRate) == nil)
            for mode in ["variation", "inpaint"] {
                node.parameters["mode"] = .text(mode)
                #expect(throws: DIssue.self) { try item.arguments(node, inputs: [:]) }
                node.parameters["endFrame"] = .integer(44100)
                let args = try item.arguments(node, inputs: inputs)
                let call = try item.model.invocation(for: item.task, inputs: inputs, parameters: args,
                    outputDirectory: URL(fileURLWithPath: "/isolated"))
                #expect(call.parameters["duration"] == .number(Decimal(source.frameCount) / Decimal(source.sampleRate)))
                if mode == "variation" {
                    #expect(call.parameters["startFrame"] == nil && call.parameters["endFrame"] == nil)
                } else {
                    #expect(!DeclaredFieldRules.hides("startFrame", on: node))
                    #expect(call.parameters["startFrame"] == .number(0))
                    #expect(call.parameters["endFrame"] == .number(44100))
                }
            }
        }
    }
}

// Only calculation and installation use a fixture. The graph, publication,
// task directory, persistence and playback reader are the application paths.
private struct PreviewWAVEngine: InferenceEngine {
    let route: DeclaredModel
    let bytes: Data
    let tasks: URL
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        guard case .declared(let call) = request.input, call.task == .music,
              call.modelID == route.model.id, backendID == route.model.engine.id,
              call.outputDirectory.deletingLastPathComponent().standardizedFileURL.path == tasks.standardizedFileURL.path,
              ProjectFiles.taskOwner(call.outputDirectory.lastPathComponent) == request.id else {
            throw InferenceFailure.invalidRequest("Unexpected WAV task")
        }
        let job = call.outputDirectory.appendingPathComponent("job", isDirectory: true)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let file = ArtifactReference(url: job.appendingPathComponent("output.wav"), mediaType: "audio/wav")
        try bytes.write(to: file.url, options: .withoutOverwriting)
        return InferenceRun(id: request.id, events: AsyncThrowingStream { stream in
            stream.yield(.artifact(file)); stream.finish()
        }, cancel: {}, outcome: { .completed(.init(artifacts: [file])) })
    }
}

extension DeclaredAudioRoutingTests {
    @Test @MainActor func declaredWAVThroughPreview() async throws {
        let routes = DeclaredModel.routes.filter { route in
            route.model.offered && route.task == .music && route.schema.output["sampleRate"] == .int(44_100) &&
                (route.model.initialMelody != nil || route.schema.inputs["sourceAudio"] != nil)
        }
        try #require(routes.contains { $0.model.initialMelody != nil })
        try #require(routes.filter { $0.schema.inputs["sourceAudio"] != nil }.count >= 3)
        for route in routes { try await checkPreview(route) }
    }

    @MainActor private func checkPreview(_ route: DeclaredModel) async throws {
        guard case .int(let channels)? = route.schema.output["channels"], [1, 2].contains(channels) else {
            throw InferenceFailure.invalidRequest("Missing channel count")
        }
        let frames = 4410, count = frames * Int(channels) * 4
        var bytes = try #require(DWaveEncoding.float32.header(dataBytes: UInt32(count), sampleRate: 44_100, channels: UInt16(channels)))
        bytes.append(Data(repeating: 0, count: count))
        bytes[47] = 0x3e
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("container-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent("test.dproject")
        let store = try await ProjectStore.create(at: url, name: "route")
        let registry = WorkflowRegistry.standard
        var render = try #require(registry.operation(route.id)).definition.makeNode()
        if render.parameters["prompt"] != nil { render.parameters["prompt"] = .text("soft piano") }
        var preview = try #require(registry.operation(WorkflowAssetContainer.previewID)).definition.makeNode()
        preview.parameters["kind"] = .text("audio")
        let graph = WorkflowGraph(nodes: [render, preview], connections: [.init(sourceNode: render.id, targetNode: preview.id)])
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: revision)
        let engine = PreviewWAVEngine(route: route, bytes: bytes, tasks: store.artifactDirectory)
        let session = WorkbenchSession(engine: engine, backendID: route.model.engine.id,
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let install = ModelID()
        let services = WorkflowServices(store: store, session: session,
            installationBookmark: { $0 == route.identity ? install : nil }) { kind, id in
            guard kind == .music, id == route.identity else { throw InferenceFailure.invalidRequest("Different model") }
            return .init(identity: id, reference: .init(directory: base, revision: route.model.executionRevision,
                installationID: install.rawValue), backendID: route.model.engine.id, installationID: install, operationID: route.id)
        }
        let c = WorkflowController(services: services)
        await c.load()
        await c.run(target: preview.id, only: false)
        try #require(c.errorMessage == nil, Comment(rawValue: route.id + " " + (c.errorMessage ?? "")))
        let run = try #require(c.runs.last)
        try #require(run.status == .completed && run.steps.count == 2)
        let ref = try #require(run.steps.first?.outputs["output"]?.asset)
        #expect(ref.kind == .audio)
        #expect(run.steps.last?.inputs["input"]?.asset == ref)
        #expect(run.steps.last?.outputs["output"]?.asset == ref)
        if route.schema.inputs["prompt"] != nil {
            var node = render
            node.parameters["prompt"] = .text("")
            let draft = QuickDraft(id: route.id + "|" + route.identity, node: node,
                                   inputs: ["prompt": .data(.text("soft piano"))])
            #expect(QuickAudioPresentation.requiresWorkflow(draft))
            let old = QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(),
                installationID: install.rawValue, status: .failed,
                outputs: [:], candidates: [], issue: "QA")
            var state = try await store.quickCreationState()
            state.runs.append(old)
            try await store.saveQuickCreationState(state, expectedRevision: state.revision)
            let quick = QuickGenerationController(store: store) { services }
            await quick.load()
            try #require(quick.canRetry(old))
            quick.retryAttempt(old.id)
            await quick.cancel()
            let next = try #require(quick.state.runs.last)
            #expect(next.retryOf == old.id && next.draft == draft)
            #expect(next.installationID == install.rawValue)
            try await quick.prepareForTermination()
        }
        try await c.close()
        try await store.close()
        let cold = try await ProjectStore.open(at: url)
        let archive = try #require(try await cold.workflowState().archive)
        #expect(archive.runs.last == run)
        let restored = try #require(archive.runs.last?.steps.last?.outputs["output"]?.asset)
        try #require(restored == ref && archive.assets.count == 1)
        let record = try #require(archive.assets.first)
        #expect(record.mediaOutput?.modelID == route.model.id)
        #expect(record.request?.model.installationID == install.rawValue)
        let (file, asset) = try await cold.workflowMedia(restored)
        let policy = try await cold.workflowAudioPlaybackPolicy(restored)
        let audio = try #require(asset.metadata.audio)
        #expect(audio.origin == .modelGenerated && audio.format.frameCount == Int64(frames))
        #expect(try Data(contentsOf: file) == bytes)
        do {
            let transport = AudioTransport(recordingEnabled: false)
            defer { transport.shutdown() }
            try transport.preparePlayback(url: file, format: audio.format, policy: policy)
            try transport.seek(toFrame: 3)
            #expect(transport.positionFrame == 3)
        }
        let eid = UUID()
        let receipt = try await cold.exportWorkflowAssets([restored], name: "clip", exportID: eid, directory: base)
        #expect(receipt.names == ["1.wav", "recipe.json"])
        #expect(try Data(contentsOf: base.appendingPathComponent("clip-\(eid).dexport/1.wav")) == bytes)
        try await cold.close()
    }
}
