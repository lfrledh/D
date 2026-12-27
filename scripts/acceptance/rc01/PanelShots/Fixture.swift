import AppKit
import DInference
@testable import DWorkbench
@testable import UI
@testable import DDesign

struct ShotError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct Offline: ModelRangeTransport {
    func download(_ range: ModelByteRange, to descriptor: Int32) async throws {
        throw ShotError("download disabled")
    }
}

private actor NoEngine: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        throw ShotError("inference disabled")
    }
}

@MainActor final class Fixture {
    let base: URL
    let language: UILanguageStore
    let model: WorkbenchModel
    let project: ProjectStore
    let chat: ChatController
    let quick: QuickGenerationController
    let flow: WorkflowController
    let library: ModelLibraryModel
    let guest: ModelLibraryModel
    let metadata: SharedLibraryStore
    let projection = SharedLibraryProjectionCache()
    let viewer = WorkflowViewerCoordinator()
    let asset: ProjectAssetMetadataSnapshot
    let reference: WorkflowAssetReference
    let image: NSImage
    var display: ChatDisplayPreferencesState { model.chatDisplaySettings }

    init(base: URL, locale: String, dark: Bool) async throws {
        self.base = base
        let lang = UILanguageStore(preferredLanguages: [locale])
        try lang.select(locale)
        guard lang.effectiveLanguageIdentifier == locale,
              let prefs = UserDefaults(suiteName: "org.codex.rc01.panels." + UUID().uuidString)
        else { throw ShotError("language or private defaults unavailable") }
        language = lang
        let manager = try await Self.inventory(base.appendingPathComponent("Inventory"), lang)
        let empty = base.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        try await manager.library.configureRoot(at: empty)
        await manager.refresh()
        guard manager.isConnectedRoot(empty), manager.snapshot?.records.isEmpty == true,
              manager.snapshot?.downloads.isEmpty == true, !manager.catalog.isEmpty
        else { throw ShotError("expected isolated empty library") }
        library = manager
        guest = try await Self.inventory(base.appendingPathComponent("Guest"), lang)
        metadata = try SharedLibraryStore()
        _ = try metadata.createTags(["QA-01", "QA-02"])
        _ = projection.entries(models: [], readiness: [:], tools: [], projects: [], language: lang,
            metadata: [:], tags: ModelNodeTagStore(settings: prefs))

        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: NoEngine(), backendID: "offline",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in throw CancellationError() })
        }, settings: prefs)
        let workbench = WorkbenchModel(projectSession: owner, language: lang)
        var style = workbench.chatDisplaySettings.preferences
        style.theme = dark ? .dark : .light
        style.textPointSize = 13
        guard workbench.chatDisplaySettings.update(style) else { throw ShotError("appearance") }
        model = workbench
        let url = base.appendingPathComponent("RC01").appendingPathExtension(ProjectPackageFormat.filenameExtension)
        await owner.createProject(at: url)
        guard let store = owner.currentStore, store.rootURL.path == url.path else { throw ShotError("project") }
        project = store
        let sample = try await store.importWorkflowPNG(Self.samplePNG(), name: "RC01.png")
        let ref = sample.record.reference
        reference = ref
        asset = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref)
        try await Self.seedGraph(store, ref)
        await owner.enableProjectQuick()
        await owner.openWorkflow()
        guard let c = owner.chat, let q = owner.projectQuick, let controller = owner.workflow,
              controller.projectInstanceID == asset.instanceID,
              controller.assetReferences[ref.assetID] == ref,
              let preview = NSImage(data: try await controller.preview(ref))
        else { throw ShotError("project owners or imported PNG unavailable") }
        try c.newSession(title: "RC01")
        try await c.flush()
        chat = c
        quick = q
        flow = controller
        image = preview
        viewer.library = metadata
    }

    private static func inventory(_ location: URL, _ lang: UILanguageStore) async throws -> ModelLibraryModel {
        let credentials = ModelCredentialServices(
            validate: { _ in throw CancellationError() }, insert: { _, _ in throw CancellationError() },
            read: { _ in throw CancellationError() }, remove: { _ in throw CancellationError() })
        let library = try await ModelLibrary(stateDirectory: location, catalog: ModelCatalog.entries(),
                                            transport: Offline(), credentialServices: credentials)
        return ModelLibraryModel(library: library, language: lang)
    }

    // Small, lossless media input. Every preview reads the published project copy.
    private static func samplePNG() throws -> Data {
        guard let chart = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 144,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 24),
            let bytes = chart.bitmapData else { throw ShotError("sample bitmap") }
        for y in 0..<144 {
            for x in 0..<240 {
                let i = chart.bytesPerRow * y + 3 * x
                bytes[i] = UInt8(x)
                bytes[i + 1] = UInt8(220 - y)
                bytes[i + 2] = UInt8(210 - x / 2)
            }
        }
        guard let data = chart.representation(using: .png, properties: [:]) else { throw ShotError("PNG") }
        return data
    }

    private static func seedGraph(_ store: ProjectStore, _ ref: WorkflowAssetReference) async throws {
        func node(_ operation: String) throws -> WorkflowNode {
            guard let op = WorkflowRegistry.standard.operation(operation) else { throw ShotError(operation) }
            return op.definition.makeNode()
        }
        var input = try node("d.value.input")
        input.dataConfiguration = .init(value: .text("RC01"))
        let middle = try node("d.value.return"), output = try node("d.value.return")
        let source = WorkflowGraph(name: "RC01", nodes: [input, middle, output], connections: [
            .init(sourceNode: input.id, targetNode: middle.id), .init(sourceNode: middle.id, targetNode: output.id)])
        let extracted = try WorkflowToolEditing.extract(source, selected: [middle.id], name: "RC01",
            inputs: [.init(name: "content", schema: .text, sourceNode: input.id, sourcePort: "output")],
            outputs: [.init(name: "answer", nodeID: middle.id, schema: .text)], tools: [])
        var graph = extracted.graph
        var media = try node("d.asset.reference")
        media.assetReference = ref
        graph.nodes += [media, try node(WorkflowAssetContainer.filterID)]
        guard let archive = try await store.workflowState().archive,
              archive.graphs.isEmpty, archive.runs.isEmpty, archive.tools?.isEmpty != false
        else { throw ShotError("expected fresh workflow archive") }
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: archive.revision,
                                         tools: [extracted.tool])
    }

    func reuse() async throws -> ModelLibraryModel.ReuseRequest {
        let empty = base.appendingPathComponent("Empty", isDirectory: true)
        await guest.refresh()
        guard library.isConnectedRoot(empty), !(await guest.configureRoot(at: empty)),
              let issue = guest.recovery, issue.key == "model.failure.otherLibraryLocation",
              let request = await guest.recover(issue, action: .reuseLibrary), guest.ownsReuse(request)
        else { throw ShotError("no isolated foreign-library conflict") }
        return request
    }

    func close() async throws {
        viewer.suspend()
        let closed = await model.projectSession.requestClose()
        try await guest.library.shutdown()
        try await library.library.shutdown()
        guard closed else { throw ShotError("project close failed") }
    }
}
