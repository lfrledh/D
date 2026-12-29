import Foundation
import CryptoKit
import AVFoundation
import ImageIO
import DInference
import DRuntime
@testable import DWorkbench

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}
private func check(_ ok: Bool, _ why: String) throws { if !ok { throw Failure(why) } }

private actor ProbeEngine: ModelEngine {
    let media: URL
    var calls = 0
    var releasing = 0
    var pins = [URL]()
    var releasedWithPins = 0
    var truncateOutput = false
    func truncate() { truncateOutput = true }
    var imageHashes: [String] = []
    var wrongSize = false
    func wrongShape() { wrongSize = true }
    var block = false
    func slow() { block = true }
    init(media: URL) { self.media = media }

    func inspect(_ model: ModelReference, residency: EngineResidency, declaration: EngineDeclaration) throws -> EngineInspection {
        let data = try Data(contentsOf: model.directory.appendingPathComponent("data"))
        let seal = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try check(seal == declaration.files.first?.sha256, "wrong file")
        return .init(seal: seal, retainedBytes: UInt64(data.count), requiredFreeBytes: 0, needsCopy: false)
    }

    func estimate(_ job: EngineJob, declaration: EngineDeclaration) -> [EngineEstimate] {
        [.init(method: nil, version: 1, resources: .init(peakBytes: 128)),
         .init(method: .layered, version: 1, resources: .init(peakBytes: 32))]
    }

    func prepare(_ request: EnginePreparation, declaration: EngineDeclaration, emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw Failure("unexpected file conversion")
    }

    func run(_ job: EngineJob, declaration: EngineDeclaration, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        let call = job.invocation
        try check(call.residency == .low && job.memoryBudgetBytes == 64, "wrong plan")
        calls += 1
        if call.task == .video {
            pins = []
            for key in ["firstFrame", "lastFrame"] {
                guard case .frame(let reference)? = call.inputs[key]?.first else { throw Failure("missing normalized frame") }
                pins.append(reference.url)
                try check(reference.width == 320 && reference.height == 180, "video frame bounds")
                let png = try Data(contentsOf: reference.url)
                try check(png.starts(with: [137,80,78,71]) && png.count == reference.byteCount, "invalid frame")
                try check(SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined() == reference.contentSHA256, "frame digest")
            }
        }
        if block {
            try await emit(.stage("ready"))
            try await Task.sleep(for: .seconds(30))
        }
        if call.task == .text {
            if let messages = call.inputs["messages"] {
                guard case .message(let last)? = messages.last, last.role == .user else { throw Failure("messages") }
                imageHashes = last.parts.compactMap {
                    if case .image(let ref) = $0 { return ref.contentSHA256 }
                    return nil
                }
            } else { try check(call.inputs["prompt"] == [.text("test")], "prompt") }
            try await emit(.textPartial(raw: "ab", reasoning: "a", text: "b"))
            return .init(textResponse: .init(rawText: "ab", reasoningText: "a", finalText: "b", finishReason: truncateOutput ? .length : .stop))
        }
        let path: String
        switch call.task {
        case .speech, .music: path = "job/output.wav"
        case .image: path = "image.png"
        case .video: path = "output.mp4"
        case .pitch: path = "pitch.json"
        default: throw Failure("task")
        }
        let url = call.outputDirectory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        switch call.task {
        case .video: try FileManager.default.copyItem(at: media.appendingPathComponent("synthetic.mp4"), to: url)
        case .image:
            let context = CGContext(data: nil, width: wrongSize ? 300 : 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, context.makeImage()!, nil)
            try check(CGImageDestinationFinalize(dest), "image")
        case .speech, .music:
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
            pcm.frameLength = 48000
            for c in 0..<2 { for i in 0..<48000 { pcm.floatChannelData![c][i] = 0 } }
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let writer = try AVAudioFile(forWriting: url, settings: settings)
            try writer.write(from: pcm)
            writer.close()
        case .pitch:
            guard case .analysis(let source)? = call.inputs["audio"]?.first else { throw Failure("audio source") }
            let pitch = PitchAnalysisResult(runID: job.id, source: source.source, inputSHA256: source.inputSHA256,
                sampleCount: source.sampleCount,
                frames: Array(repeating: .init(pitchHz: nil, confidence: 0, voiced: false), count: source.sampleCount / 256))
            try JSONEncoder().encode(pitch).write(to: url)
        default: throw Failure("unreachable")
        }
        return .init(artifacts: [.init(url: url, mediaType: call.task.resultMediaType!)])
    }
    func release() {
        if pins.count == 2 && pins.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
            releasedWithPins += 1
        }
        releasing += 1
    }
}

@main private enum Probe {
    @MainActor private static func verifyPhotos(_ state: ChatState, root: URL, store: ProjectStore) async throws {
        let refs = try JSONDecoder().decode([WorkflowAssetReference].self, from: Data(contentsOf: root.appendingPathComponent("photos.json")))
        let matches = state.sessions.filter { $0.draft == "keep" }
        guard matches.count == 1, let s = matches.first, s.attachments.isEmpty,
              s.attempts.count == 1, let a = s.attempts.first, a.status == .completed,
              a.response?.finalText == "b", a.response?.reasoningText == "a",
              refs.count == 8, Set(refs.map(\.sha256)).count == 8,
              a.inputs["images"]?.datum?.assetReferences == refs,
              s.messages.first(where: { $0.id == a.userMessageID })?.attachments.map(\.reference) == refs
        else { throw Failure("photo draft or order lost") }
        for ref in refs {
            let bytes = try await store.workflowData(ref)
            try check(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == ref.sha256, "missing original photo")
        }
    }

    static func main() async {
        do { try await test() }
        catch { print("FAIL", error); exit(1) }
    }
    @MainActor static func test() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let media = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        if CommandLine.arguments[3] == "corrupt-index" {
            let history = WorkflowRegistry.standard
            try check(history.operation(WorkflowModelRoutes.fluxDev) != nil, "missing legacy editor")
            try check(history.operation("") == nil, "empty operation ID")
            do {
                _ = try ModelCatalog.entries()
                throw Failure("invalid model index accepted")
            } catch is Failure { throw Failure("invalid model index accepted") }
            catch { print("OK index unavailable, history remains readable") }
            return
        }
        if CommandLine.arguments[3] == "revised" {
            let store = try await ProjectStore.open(at: root.appendingPathComponent("Demo.dproject"))
            let chat = ChatController(store: store) { throw Failure("entered revised executor") }
            await chat.load()
            try await verifyPhotos(chat.state, root: root, store: store)
            guard let s = chat.state.sessions.first, let a = s.attempts.last,
                  let old = a.node.parameters["modelID"]?.string,
                  let route = DeclaredModel.route(a.node.operationID), old != route.identity,
                  !WorkflowModelRoutes.permitsSelection(operationID: route.id, modelID: old)
            else { throw Failure("revision not isolated") }
            try chat.updateDraft("new revision", sessionID: s.id)
            do { try await chat.send(sessionID: s.id); throw Failure("sent to changed model") }
            catch let issue as DIssue where issue.code == "model.availability.notInThisVersion" {}
            do { try await chat.reproduce(a.id, sessionID: s.id); throw Failure("replayed to changed model") }
            catch let issue as DIssue where issue.code == (a.node.parameters["seed"] == nil ? "chat.error.replayMissingParameters" : "model.availability.notInThisVersion") {}
            try await chat.flush()
            try await store.close()
            print("OK read prior revision, rejected cross-revision execution")
            return
        }
        if CommandLine.arguments[3] == "removed" {
            let catalog = try DeclaredModel.catalog.get()
            try check(catalog.models.isEmpty && catalog.engines.isEmpty, "engine removal fixture")
            // Missing graph definitions must still block editing. Check playback
            // separately on the same results saved without their source graph.
            let frozen = try await ProjectStore.open(at: root.appendingPathComponent("Frozen.dproject"))
            let unsupported = try await frozen.workflowState()
            try check(unsupported.archive == nil && unsupported.readOnlyCode == "workflow.readOnly.operation"
                      && unsupported.originalBytes != nil, "missing operation must remain read-only")
            try await frozen.close()
            let store = try await ProjectStore.open(at: root.appendingPathComponent("Demo.dproject"))
            let state = try await store.workflowState()
            guard let archive = state.archive else { throw Failure("archive after removal: \(state.readOnlyReason ?? "-")") }
            var verified = Set<EngineTask>()
            for record in archive.assets {
                guard case .declared(let call)? = record.request?.input,
                      [.video, .music, .speech].contains(call.task) else { continue }
                try check(record.mediaOutput?.modelID == call.modelID, "archived output identity")
                let bytes = try await store.workflowData(record.reference)
                try check(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == record.reference.sha256, "archived output bytes")
                if call.task != .video { _ = try await store.workflowAudioPlaybackPolicy(record.reference) }
                verified.insert(call.task)
            }
            try check(verified == [.video, .music, .speech], "incomplete archive after removal")
            let chat = ChatController(store: store) { throw Failure("entered executor") }
            await chat.load()
            try await verifyPhotos(chat.state, root: root, store: store)
            guard let s = chat.state.sessions.first, let a = s.attempts.last, a.response?.finalText == "b",
                  WorkflowRegistry.standard.operation(a.node.operationID) == nil else { throw Failure("archived answer") }
            for key in ["maximumPromptTokens", "modelID", "extra"] {
                var bad = a.node
                if key == "maximumPromptTokens" { bad.parameters.removeValue(forKey: key) }
                else { bad.parameters[key] = .text("forged") }
                try check((try? ChatState.validateNode(bad)) == nil, "accepted bad chat field \(key)")
            }
            let fork = try chat.forkSession(s.id)
            try chat.updateDraft("hold", sessionID: fork)
            try await chat.flush()
            let saved = try await store.chatState().sessions.first { $0.id == fork }
            try check(saved?.draft == "hold" && saved?.attempts.last?.node == a.node, "lost fork")
            do { try await chat.send(sessionID: fork); throw Failure("sent removed model") }
            catch let issue as DIssue where issue.code == "model.availability.notInThisVersion" {}
            do { try await chat.reproduce(a.id, sessionID: s.id); throw Failure("replayed removed model") }
            catch let issue as DIssue where issue.code == (a.node.parameters["seed"] == nil ? "chat.error.replayMissingParameters" : "model.availability.notInThisVersion") {}
            try await verifyPhotos(try await store.chatState(), root: root, store: store)
            print("OK removed chat readable, fork saved, altered and new requests rejected")
            try await store.close()
            print("OK archived video, music and speech without their engines")
            return
        }
        let reopen = CommandLine.arguments[3] == "reopen"
        let catalog = try DeclaredModel.catalog.get()
        try catalog.validate(languageKeys: ["purpose", "option"])
        let routes = DeclaredModel.routes
        try check(Set(routes.map(\.task)) == Set(EngineTask.allCases), "isolated six-task resource")
        let library = try await ModelLibrary(stateDirectory: root.appendingPathComponent("index"))
        let package = root.appendingPathComponent("Demo.dproject")
        let store = try await reopen ? ProjectStore.open(at: package) : ProjectStore.create(at: package, name: "Demo")
        var failed = 0
        for route in routes {
            do { try await exercise(route, root: root, media: media, store: store, library: library, reopen: reopen) }
            catch { failed += 1; print("FAIL", route.task, error) }
        }
        try await store.close()
        if reopen {
            try FileManager.default.copyItem(at: package, to: root.appendingPathComponent("Frozen.dproject"))
            let results = try await ProjectStore.open(at: package)
            guard let archive = try await results.workflowState().archive else { throw Failure("before removal") }
            _ = try await results.saveWorkflow(graphs: [], runs: [], expectedRevision: archive.revision)
            try await results.close()
        }
        try await library.shutdown()
        try check(failed == 0, "failed tasks \(failed)")
    }

    @MainActor static func exercise(_ route: DeclaredModel, root: URL, media: URL,
                                    store: ProjectStore, library: ModelLibrary, reopen: Bool) async throws {
        let spec = route.model
        let resource = root.appendingPathComponent("files").appendingPathComponent(spec.id)
        let receipt = root.appendingPathComponent(spec.id + ".json")
        let id: ModelID
        if reopen {
            id = try JSONDecoder().decode(ModelID.self, from: Data(contentsOf: receipt))
        } else {
            id = try await library.registerExisting(at: resource, catalogID: spec.id)
            try JSONEncoder().encode(id).write(to: receipt)
        }
        let lease = try await library.acquire(id)
        let reference = lease.reference
        try check(reference.directory.resolvingSymlinksInPath().path == resource.resolvingSymlinksInPath().path
                  && reference.revision == spec.revision, "retained installation")
        await library.release(lease)
        guard let op = WorkflowRegistry.standard.operation(route.id) else { throw Failure("operation") }
        try check(op.definition.title == spec.display.name && op.definition.quickCategory == route.category, "projection")
        let engine = ProbeEngine(media: media)
        let backend = try RegisteredEngine(id: spec.engine.id, versions: [spec.engine.id: 1], engine: engine,
            models: [spec], languageKeys: ["purpose","option"]) { request in
            guard request.model == reference, case .declared(let call) = request.input,
                  call.outputDirectory.deletingLastPathComponent().path == store.artifactDirectory.path,
                  ProjectFiles.taskOwner(call.outputDirectory.lastPathComponent) == request.id else {
                throw Failure("unowned input or output")
            }
            return (call.outputDirectory, .installation)
        }
        let runtime = try InferenceRuntime(backends: [backend], configuration: .init(memoryBudgetBytes: 64),
                                           decideLowMemory: { _ in .allowOnce })
        let session = WorkbenchSession(engine: runtime, backendID: spec.engine.id,
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in },
            modelAdapters: [.init(kind: route.kind, modelRevision: spec.revision, operationID: route.id,
                title: spec.display.name, backendID: spec.engine.id, validateModel: { url in
                    let model = ModelReference(directory: url, revision: spec.revision)
                    _ = try await engine.inspect(model, residency: .full, declaration: spec)
                    return model
                })])
        let defaults = UserDefaults(suiteName: "probe-" + UUID().uuidString)!
        let project = ProjectSession(sessionFactory: { _ in session }, settings: defaults, modelLibrary: library)
        let fixture = root.appendingPathComponent(spec.id + ".dproject")
        if reopen {
            try check(await project.openProject(at: fixture) != nil, "selector reopen")
        } else {
            await project.createProject(at: fixture)
        }
        let selection = try await project.selectWorkflowInstallation(id: id)
        try check(selection.id == route.identity && project.workflowInstallationID(for: selection.id) == id, "selection identity")
        try check(await project.requestClose(), "close selector")
        print("OK selection", route.task)
        let service: @MainActor () -> WorkflowServices = {
            WorkflowServices(store: store, session: session, installationBookmark: { _ in id }) { kind, identity in
                try check(kind == route.kind && identity == route.identity, "wrong selection")
                let current = try await library.acquire(id)
                return .init(identity: identity, reference: current.reference, backendID: spec.engine.id,
                    installationID: id, operationID: route.id, release: { await library.release(current) })
            }
        }
        let quickService = service()
        let quick = QuickGenerationController(store: store) { quickService }
        await quick.load()
        if reopen {
            guard quick.state.runs.contains(where: { $0.draft.node.operationID == route.id && $0.status == .cancelled }),
                  let saved = quick.state.runs.first(where: { $0.draft.node.operationID == route.id }),
                  saved.status == .completed, let ref = saved.outputs["output"]?.asset else { throw Failure("lost result") }
            try check(try await !store.workflowData(ref).isEmpty, "empty saved asset")
            guard let archive = try await store.workflowState().archive,
                  archive.graphs.contains(where: { $0.nodes.first?.operationID == route.id }),
                  let record = archive.assets.first(where: { $0.reference == ref }),
                  let request = record.request, request.model == reference,
                  case .declared(let call) = request.input, call.modelID == spec.id else { throw Failure("lost graph or request") }
            if route.task == .pitch { try check(call.seed == 42, "lost pitch seed") }
            if route.ordered {
                let chat = try await store.chatState()
                try await verifyPhotos(chat, root: root, store: store)
                try check(chat.sessions.first?.attempts.last?.response?.finalText == "b", "chat reopen")
            }
            try check(await engine.calls == 0, "reopen must not execute")
            print("OK reopened", route.task)
            return
        }
        var node = op.definition.makeNode()
        var inputs = [String: WorkflowValue]()
        if route.task == .pitch {
            let source = try await store.publishWorkflowAsset(data: Data(contentsOf: media.appendingPathComponent("synthetic.wav")),
                mediaType: "audio/wav", name: "Audio", operationID: "d.asset.import")
            inputs["audio"] = .asset(source.record.reference)
        } else {
            node.parameters[route.task == .text ? "task" : route.task == .speech ? "text" : "prompt"] = .text("test")
        }
        if route.task == .video {
            let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            for key in ["firstFrame", "lastFrame"] {
                context.setFillColor((key == "firstFrame" ? CGColor(red: 1, green: 0, blue: 0, alpha: 1)
                                                           : CGColor(red: 0, green: 0, blue: 1, alpha: 1)))
                context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
                let jpeg = NSMutableData()
                let output = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil)!
                CGImageDestinationAddImage(output, context.makeImage()!, nil)
                try check(CGImageDestinationFinalize(output), "encode frame")
                let original = try await store.publishWorkflowAsset(data: jpeg as Data, mediaType: "image/jpeg",
                    name: "Frame", operationID: "d.asset.import")
                inputs[key] = .asset(original.record.reference)
            }
        }
        try WorkflowRegistry.standard.validate(node)
        guard let archive = try await store.workflowState().archive else { throw Failure("workflow read") }
        let graph = WorkflowGraph(nodes: [node])
        _ = try await store.saveWorkflow(graphs: archive.graphs + [graph], runs: archive.runs, expectedRevision: archive.revision)
        let execution = service()
        if route.ordered { try execution.useBackgroundLanguageAdmission() }
        try execution.beginPlan()
        do {
            let step = UUID()
            var call = WorkflowExecutionContext(node: node, stepID: step, inputs: inputs, graphID: graph.id)
            if route.task == .text {
                var photos: [PreparedVisualInput] = []
                var frames = [WorkflowServices.PreparedVideoFrame]()
                let wired: [String: WorkflowValue] = ["prompt": .data(.text("test"))]
                let binding = WorkflowModelBinding(identity: route.identity, reference: reference,
                    backendID: spec.engine.id, installationID: id, operationID: route.id, release: {})
                let directory = store.artifactDirectory.appendingPathComponent(step.uuidString)
                do {
                    _ = try await route.request(.init(node: node, stepID: step, inputs: wired), binding: binding,
                                                host: execution, directory: directory, frames: &frames, photos: &photos)
                    throw Failure("literal and connected text both accepted")
                } catch InferenceFailure.invalidRequest {}
                var connected = node
                connected.parameters["task"] = .text("")
                call = .init(node: connected, stepID: step, inputs: wired, graphID: graph.id)
                let planned = try await route.request(call, binding: binding, host: execution, directory: directory, frames: &frames, photos: &photos)
                try check(planned.priority == (route.ordered ? .background : nil), "lost admission priority")
            }
            if route.task == .image {
                execution.publicationCheckpoint = { stage in
                    if case .assetDurable = stage { throw ProjectStoreError.io("fixture") }
                }
                do { _ = try await execution.executeCall(call); throw Failure("expected failed publication") }
                catch is WorkflowSaveFailure {}
                execution.publicationCheckpoint = nil
                var changed = node
                changed.parameters["prompt"] = .text("unrelated")
                do {
                    _ = try await execution.executeCall(.init(node: changed, stepID: step, inputs: inputs, graphID: graph.id))
                    throw Failure("reused output for unrelated prompt")
                } catch let issue as DIssue where issue.code == "workflow.issue.noFrozenCallSave" {}
                try check(execution.hasPendingPublication(stepID: step), "lost pending owner")
            }
            let result = try await execution.executeCall(call)
            guard case .outputs(let values) = result, let ref = values["output"]?.asset,
                  ref.kind == route.output else { throw Failure("output") }
            if route.task == .video {
                let record = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref).record
                guard case .declared(let made)? = record?.request?.input else { throw Failure("missing video call") }
                for key in ["firstFrame", "lastFrame"] {
                    guard case .frame(let frame)? = made.inputs[key]?.first else { throw Failure("missing receipt") }
                    guard let source = inputs[key]?.asset else { throw Failure("missing source") }
                    let untouched = try await store.workflowData(source)
                    try check(untouched.starts(with: [0xff,0xd8]) && record?.metadata[key + ".originalSHA256"] == source.sha256,
                              "wrong original")
                    try check(record?.metadata[key + ".originalAssetID"] == source.assetID.uuidString, "swapped endpoints")
                    try check(!FileManager.default.fileExists(atPath: frame.url.path), "temporary frame still present")
                    try check(record?.metadata[key + ".normalizedSHA256"] == frame.contentSHA256, "lost frame provenance")
                }
            }
            await execution.finish()
        } catch { await execution.finish(); throw error }
        print("OK workflow", route.task)
        try check(quick.useSettings(node, inputs: inputs), "could not select: \(quick.error ?? "")")
        try await quick.flush()
        try check(quick.canStart, "cannot submit: \(String(describing: quick.inputIssue))")
        if route.task == .image {
            quickService.publicationCheckpoint = { stage in
                if case .assetDurable = stage { throw ProjectStoreError.io("fixture") }
            }
        }
        quick.start()
        await quick.waitForCompletion()
        if route.task == .image {
            try check(quick.pendingSaveRunID != nil && quickService.hasPendingSaves, "missing staged publication")
            quickService.publicationCheckpoint = nil
            await quick.retrySave()
            try check(quick.pendingSaveRunID == nil && !quickService.hasPendingSaves, "retry failed")
        }
        let run = quick.state.runs.last
        try check(run?.status == .completed && run?.draft.node.operationID == route.id,
                  "quick: \(quick.error ?? "") \(run?.issue ?? "")")
        try await quick.flush()
        print("OK quick", route.task)
        if route.task != .pitch {
            guard let run, let ref = run.outputs["output"]?.asset,
                  let record = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref).record,
                  let request = record.request else { throw Failure("collected recipe") }
            let installed = QuickRecipeInstallation(identity: route.identity, selected: id.rawValue,
                                                    executable: id.rawValue, revision: spec.executionRevision)
            let controller = WorkflowController(services: service())
            let mapping = Dictionary(uniqueKeysWithValues: record.parents.map { ($0, $0) })
            func recipe(_ draft: QuickRunRecord) throws -> WorkflowGraph {
                try controller.recipeGraph(draft, record: record, input: request.input,
                    mapping: mapping, installation: installed, name: "Recipe")
            }
            let graph = try recipe(run)
            let key = route.task == .speech ? "text" : "prompt"
            let field = route.task == .text ? "task" : key
            guard let rebuilt = graph.nodes.first(where: { $0.operationID == route.id }),
                  rebuilt.recipeInstallation == installed, rebuilt.parameters[field] == .text(""),
                  graph.nodes.first?.parameters["text"] == .text("test"),
                  graph.connections.contains(where: { $0.targetNode == rebuilt.id && $0.targetPort == key }),
                  graph.connections.contains(where: { $0.sourceNode == rebuilt.id && $0.sourcePort == "output" }),
                  !graph.nodes.contains(where: { $0.operationID == "d.value.candidates" }) else { throw Failure("recipe wiring") }
            try await quickService.checkPlannedModel(rebuilt, kind: route.kind, hasReference: false, original: request)
            func changed(_ update: (inout QuickDraft) -> Void) throws -> QuickRunRecord {
                var draft = run.draft
                update(&draft)
                let bytes = try JSONEncoder().encode(run)
                guard var object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw Failure("fixture") }
                object["draft"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft))
                return try JSONDecoder().decode(QuickRunRecord.self, from: JSONSerialization.data(withJSONObject: object))
            }
            let badPrompt = try changed { $0.node.parameters[field] = .text("other prompt") }
            do { _ = try recipe(badPrompt); throw Failure("changed prompt accepted") }
            catch is QuickRecipeFailure {}
            let alteredSeed = try changed { $0.node.parameters["seed"] = .text("99") }
            do { _ = try recipe(alteredSeed); throw Failure("changed seed accepted") }
            catch is QuickRecipeFailure where route.acceptsSeed {}
            catch let issue as DIssue where !route.acceptsSeed && issue.code == "workflow.validation.unknownField"
                    && issue.arguments?["fieldID"] == "seed" {}
            if run.draft.node.parameters["loadingStrategy"] != nil {
                let alteredLoading = try changed { $0.node.parameters["loadingStrategy"] = .text("resident") }
                do { _ = try recipe(alteredLoading); throw Failure("changed loading policy accepted") }
                catch is QuickRecipeFailure {}
            }
            if route.task == .video {
                let other = try changed { $0.inputs["lastFrame"] = $0.inputs["firstFrame"] }
                do { _ = try recipe(other); throw Failure("other frame accepted") }
                catch is QuickRecipeFailure {}
            }
            let replay = service()
            try replay.beginPlan()
            do {
                var incoming = [String: WorkflowValue]()
                for wire in graph.connections where wire.targetNode == rebuilt.id {
                    guard let input = graph.nodes.first(where: { $0.id == wire.sourceNode }),
                          case .outputs(let emitted) = try await replay.executeCall(.init(
                              node: input, stepID: UUID(), inputs: [:], graphID: graph.id)),
                          let value = emitted[wire.sourcePort] else { throw Failure("missing source") }
                    incoming[wire.targetPort] = value
                }
                guard case .outputs(let values) = try await replay.executeCall(.init(
                    node: rebuilt, stepID: UUID(), inputs: incoming, graphID: graph.id)),
                      let result = values["output"]?.asset, result.kind == ref.kind,
                      let actual = try await store.assetMetadataSnapshot(id: result.assetID, reference: result).record,
                      case .declared(let call)? = actual.request?.input,
                      case .declared(let saved) = request.input,
                      call.seed == saved.seed, call.parameters == saved.parameters,
                      call.inputs[key] == saved.inputs[key], actual.request?.loadingSelection == request.loadingSelection else {
                    throw Failure("cannot execute restored recipe")
                }
                if route.task == .video {
                    for port in ["firstFrame", "lastFrame"] {
                        try check(actual.metadata[port + ".normalizedSHA256"] == record.metadata[port + ".normalizedSHA256"],
                                  "different frame after replay")
                    }
                }
                await replay.finish()
            } catch { await replay.finish(); throw error }
            print("OK recipe", route.task)
        }

        if route.ordered {
            try check(!WorkflowModelRoutes.supportsTemplatePreview(node.operationID),
                      "declared chat must not render an unrelated tokenizer preview")
            let chat = ChatController(store: store, makeServices: service)
            await chat.load()
            let sessionID = try chat.newSession(initialDraft: "Hello")
            try chat.selectModelConfiguration(node, sessionID: sessionID)
            try await chat.send(sessionID: sessionID)
            await chat.waitForCompletion()
            try await chat.flush()
            let response = chat.state.sessions.first?.attempts.last?.response
            try check(response?.reasoningText == "a" && response?.finalText == "b", "chat: \(chat.error ?? "")")
            guard let sent = chat.state.sessions.first?.attempts.last else { throw Failure("absent answer") }
            try check((sent.node.parameters["seed"] != nil) == route.acceptsSeed, "chat seed capability")
            if !route.acceptsSeed {
                do {
                    try await chat.reproduce(sent.id, sessionID: sessionID)
                    throw Failure("reproduced unseeded request")
                } catch let issue as DIssue where issue.code == "chat.error.replayMissingParameters" {}
            }
            print("OK chat", route.acceptsSeed ? "with seed" : "without seed")
            do {
                let sessionID = try chat.newSession(initialDraft: "photos")
                try chat.selectModelConfiguration(node, sessionID: sessionID)
                let cg = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                var pictures = [WorkflowAssetReference]()
                for i in 0..<8 {
                    cg.setFillColor(CGColor(red: CGFloat(i)/8, green: 0, blue: 1, alpha: 1))
                    cg.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
                    let data = NSMutableData()
                    let dst = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
                    CGImageDestinationAddImage(dst, cg.makeImage()!, nil)
                    try check(CGImageDestinationFinalize(dst), "encode chat picture")
                    let ref = try await store.importWorkflowPNG(data as Data, name: "image-\(i).png").record.reference
                    pictures.append(ref)
                    _ = try await chat.addAttachment(ref, name: "image-\(i).png", sessionID: sessionID)
                }
                try await chat.send(sessionID: sessionID)
                await chat.waitForCompletion()
                try await chat.flush()
                guard let sent = chat.selectedSession?.attempts.last, sent.status == .completed else {
                    throw Failure("photo chat: \(chat.error ?? "")")
                }
                try check(sent.inputs["images"]?.datum?.assetReferences == pictures, "photo order")
                try check(await engine.imageHashes == pictures.map(\.sha256), "engine photo order")
                let clip = try await store.importWorkflowMediaFile(at: media.appendingPathComponent("synthetic.mp4")).record.reference
                try chat.updateDraft("keep", sessionID: sessionID)
                for (ref, code) in [(pictures[0], "media.sources.limit"), (clip, "workflow.issue.videoInputUnsupported")] {
                    let id = try await chat.addAttachment(ref, name: "extra", sessionID: sessionID)
                    let old = chat.selectedSession, count = await engine.calls
                    do { try await chat.send(sessionID: sessionID); throw Failure("accepted " + code) }
                    catch let issue as DIssue where issue.code == code {}
                    try check(chat.selectedSession == old && !chat.isRunning, "mutated refused input")
                    try check(await engine.calls == count, "ran refused input")
                    try chat.removeAttachment(id, sessionID: sessionID)
                }
                try await chat.flush()
                try JSONEncoder().encode(pictures).write(to: root.appendingPathComponent("photos.json"), options: .withoutOverwriting)
                print("OK 8 images, rejected historical overflow and video before submit")
            }
        }
        if route.task == .image {
            await engine.wrongShape()
            let step = UUID()
            let service = service()
            try service.beginPlan()
            do {
                _ = try await service.executeCall(.init(node: node, stepID: step, inputs: inputs, graphID: graph.id))
                throw Failure("bad image accepted")
            } catch let issue as DIssue where issue.code == "project.failure.imageDeclarationOrDecodeMismatch" {}
            try check(!service.hasPendingPublication(stepID: step), "invalid output offered for retry")
            await service.finish()
        }
        var completed = (route.ordered || route.task == .image ? 3 : 2) + (route.task == .pitch ? 0 : 1)
        if route.ordered { completed += 1 }
        if route.task == .text {
            await engine.truncate()
            for retry in [false, true] {
                let owner = service()
                try owner.beginPlan()
                let call = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: inputs)
                do {
                    if retry {
                        owner.publicationCheckpoint = { stage in
                            if case .assetDurable = stage { throw ProjectStoreError.io("fixture") }
                        }
                        do { _ = try await owner.executeCall(call); throw Failure("missing save failure") }
                        catch is WorkflowSaveFailure {}
                        owner.publicationCheckpoint = nil
                        _ = try await owner.retryQuickPublications(call)
                    } else {
                        _ = try await owner.executeCall(call)
                    }
                    throw Failure("accepted truncated output")
                } catch let failure as WorkflowOutputValidationFailure {
                    try check(failure.end.cause == .length, "lost interruption")
                    let saved = try await store.workflowLanguageContent(failure.raw)
                    try check(saved.response?.finalText == "b" && saved.end?.cause == .length, "lost partial")
                }
                await owner.finish()
                completed += 1
                try check(await engine.calls == completed, "save retry repeated inference")
            }
        }
        try check(await engine.calls == completed, "duplicate or missing execution")
        await engine.slow()
        quick.start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await engine.calls == completed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await quick.cancel()
        await quick.waitForCompletion()
        try check(quick.state.runs.last?.status == .cancelled, "stop")
        try check(await engine.releasing == completed + 1, "cancel not drained")
        if route.task == .video {
            try check(await engine.releasedWithPins == completed + 1, "frame lifetime before release")
            let pins = await engine.pins
            try check(pins.count == 2 && pins.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
                      "frames not removed after stop")
        }
        try await quick.prepareForTermination()
        await runtime.shutdown()
        print("OK stopped", route.task)
    }
}
