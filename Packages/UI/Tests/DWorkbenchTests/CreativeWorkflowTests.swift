#if DEBUG
import CoreGraphics
import DInference
@testable import DMedia
@testable import DWorkbench
import Foundation
import Testing

private struct UnusedModelEngine: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        Issue.record("A media tool requested model inference.")
        throw CancellationError()
    }
}

@Suite(.serialized) @MainActor
struct CreativeWorkflowTests {
    static func makeStore() async throws -> ProjectStore {
        let parent = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
        return try await ProjectStore.create(at: parent.appendingPathComponent("Creative-\(UUID()).dproject"), name: "Creative")
    }

    static func controller(_ store: ProjectStore) -> WorkflowController {
        let session = WorkbenchSession(engine: UnusedModelEngine(), backendID: "none", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        return WorkflowController(services: WorkflowServices(store: store, session: session) { _,_ in
            Issue.record("A program node tried to resolve a model.")
            throw CancellationError()
        })
    }

    static func roundTrip(store: ProjectStore, node: WorkflowNode,
                          inputs: [(String, WorkflowAssetReference)]) async throws -> Data {
        let op = try #require(WorkflowRegistry.standard.operation("d.asset.reference"))
        var graph = WorkflowGraph(name: "Media", nodes: [node])
        for (port, ref) in inputs {
            var source = op.definition.makeNode()
            source.assetReference = ref
            graph.nodes.append(source)
            graph.connections.append(.init(sourceNode: source.id, targetNode: node.id, targetPort: port))
        }
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: revision)
        let c = controller(store)
        await c.load()
        #expect(c.registry.definitions.contains { $0.id == node.operationID })
        let before = try #require(c.graph?.nodes)
        c.addNode(operationID: node.operationID)
        #expect(c.graph?.nodes.count == before.count + 1)
        #expect(c.graph?.nodes.last?.operationID == node.operationID)
        try #require(c.canUndo)
        c.undo()
        #expect(c.graph?.nodes == before)
        await c.run(target: node.id, only: false)
        let run = try #require(c.runs.last)
        try #require(run.status == .completed, "\(c.errorMessage ?? "missing result")")
        let ref = try #require(run.steps.last?.outputs["output"]?.asset)
        let data = try await store.workflowData(ref)
        try await c.close(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let archive = try #require(try await reopened.workflowState().archive)
        #expect(archive.runs.last == run)
        let saved = try #require(archive.assets.first { $0.reference == ref })
        #expect(saved.parents == inputs.map(\.1))
        #expect(saved.request == nil)
        #expect(saved.operationID == node.operationID)
        let restored = try await reopened.workflowData(ref)
        #expect(data == restored)
        try await reopened.close()
        return restored
    }

    // A shaded orange with a stem and a leaf on a plain background.
    nonisolated static func still() throws -> Data {
        let picture = try WorkflowImageProcessor.render(width: 512, height: 512) { ctx in
            ctx.setFillColor(gray: 0.95, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
            ctx.setFillColor(gray: 0.82, alpha: 1)
            ctx.fillEllipse(in: CGRect(x: 120, y: 52, width: 328, height: 55))
            ctx.setFillColor(red: 0.35, green: 0.19, blue: 0.07, alpha: 1)
            ctx.fill(CGRect(x: 251, y: 313, width: 10, height: 110))
            ctx.setFillColor(red: 0.08, green: 0.53, blue: 0.18, alpha: 1)
            ctx.fillEllipse(in: CGRect(x: 255, y: 388, width: 110, height: 46))
            for radius in stride(from: 156, through: 1, by: -1) {
                let t = 1.0 - CGFloat(radius) / 156
                let r = CGFloat(radius)
                ctx.setFillColor(red: 0.82 + t * 0.18, green: 0.29 + t * 0.46, blue: 0.01, alpha: 1)
                ctx.fillEllipse(in: CGRect(x: 256 - 64*t - r, y: 220 + 65*t - r, width: 2*r, height: 2*r))
            }
        }
        return try PNGImageCodec().encode(picture, options: .init(quality: nil, background: nil))
    }

    private func imageTool(_ id: String) throws -> WorkflowNode {
        var node = try #require(WorkflowRegistry.standard.operation(id)).definition.makeNode()
        if id == CreativeImage.caption {
            node.parameters["text"] = .text("Orange\n橙子")
            node.parameters["color"] = .text("#0022FF")
            node.parameters["size"] = .integer(44)
            node.parameters["x"] = .decimal(0.08)
            node.parameters["y"] = .decimal(0.03)
            node.parameters["alignment"] = .text("left")
            node.parameters["verticalAnchor"] = .decimal(0) // origin of the two measured lines is their top left
        }
        return node
    }

    @Test(arguments: [CreativeImage.caption, CreativeImage.cutout])
    func imageToolPersists(_ id: String) async throws {
        let input = try Self.still()
        let store = try await Self.makeStore()
        let source = try await store.publishWorkflowAsset(data: input, mediaType: "image/png",
            metadata: .init(width: 512, height: 512), name: "Orange", operationID: "d.asset.reference").record.reference
        let output = try await Self.roundTrip(store: store, node: imageTool(id), inputs: [("input",source)])
        let pixels = try WorkflowImageProcessor.decode(output, codecs: .standard).image
        try #require(pixels.width == 512 && pixels.height == 512)
        let bytes = try #require(pixels.dataProvider?.data)
        defer { withExtendedLifetime(bytes) {} }
        let raw = try #require(CFDataGetBytePtr(bytes))
        if id == CreativeImage.cutout {
            #expect(raw[3] < 20)
            #expect(raw[260 * pixels.bytesPerRow + 256 * 4 + 3] > 230)
        } else {
            func blue(_ rows: Range<Int>) -> Int {
                rows.reduce(0) { count, y in
                    count + (40..<212).filter { x in
                        let i = y * pixels.bytesPerRow + x * 4
                        return raw[i + 2] > 200 && raw[i] < 30
                    }.count
                }
            }
            #expect(blue(12..<60) > 50)
            #expect(blue(70..<120) > 50)
        }
    }

    @Test(arguments: [CreativeImage.caption, CreativeImage.cutout])
    func rejectsCorruptionAndCancellation(_ id: String) async throws {
        let parameters = try imageTool(id).parameters
        #expect(throws: WorkflowImageProcessorError.self) {
            _ = try WorkflowImageProcessor.process(Data([1,2]), operationID: id, parameters: parameters)
        }
        var invalid = parameters
        invalid["invalid"] = .integer(42)
        #expect(throws: WorkflowImageProcessorError.self) { try CreativeImage.validate(id, invalid) }
        let input = try Self.still()
        let task = Task {
            try WorkflowImageProcessor.process(input, operationID: id, parameters: parameters)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test(arguments: [CreativeImage.caption, CreativeImage.cutout])
    func cancelledAfterRenderingNeverPublishes(_ id: String) async throws {
        let store = try await Self.makeStore()
        let input = try Self.still()
        let original = try await store.publishWorkflowAsset(data: input, mediaType: "image/png",
            metadata: .init(width: 512, height: 512), name: "Source", operationID: "d.asset.reference").record.reference
        let service = Self.controller(store).services
        let op = try imageTool(id)
        let context = WorkflowExecutionContext(node: op, stepID: UUID(), inputs: ["input": .asset(original)])
        try service.beginPlan()
        do {
            _ = try await service.publishTransform(context, parents: [original]) {
                let product = try await WorkflowCPU.run {
                    try WorkflowImageProcessor.process(input, operationID: id, parameters: op.parameters)
                }
                await service.cancel()
                return .init(data: product.data, mediaType: product.mediaType,
                             metadata: product.metadata, details: product.details)
            }
            Issue.record("Cancelled output committed")
        } catch is CancellationError {}
        #expect(service.cancelled)
        #expect(!service.hasPendingPublication(stepID: context.stepID))
        #expect(try await store.workflowState().archive?.assets.map(\.reference) == [original])
        #expect(try await store.workflowData(original) == input)
        try await store.close()
    }

    @Test func layeredImagesPreservePlacementAlphaAndBothParents() async throws {
        var node = try imageTool(CreativeImage.layer)
        node.parameters = ["x": .decimal(0.25), "y": .decimal(0.25), "size": .decimal(0.5), "opacity": .decimal(0.5)]
        for invalid in [0.0, -0.1, 4.1, .infinity, .nan] {
            var fields = node.parameters
            fields["size"] = .decimal(invalid)
            #expect(throws: WorkflowImageProcessorError.self) { try CreativeImage.validate(CreativeImage.layer, fields) }
        }
        let store = try await Self.makeStore()
        func input(_ name: String, _ foreground: Bool) async throws -> WorkflowAssetReference {
            let cg = try WorkflowImageProcessor.render(width: 128, height: 128) { ctx in
                ctx.clear(CGRect(x: 0, y: 0, width: 128, height: 128))
                ctx.setFillColor(gray: foreground ? 1 : 0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: foreground ? 64 : 128, height: 128))
            }
            let png = try PNGImageCodec().encode(cg, options: .init(quality: nil, background: nil))
            return try await store.publishWorkflowAsset(data: png, mediaType: "image/png",
                metadata: .init(width: 128, height: 128), name: name, operationID: "d.asset.reference").record.reference
        }
        let bg = try await input("Base", false)
        let fg = try await input("Overlay", true)
        let data = try await Self.roundTrip(store: store, node: node, inputs: [("input", bg), ("foreground", fg)])
        let pixels = try WorkflowImageProcessor.decode(data, codecs: .standard).image
        try #require(pixels.width == 128 && pixels.height == 128)
        let bytes = try #require(pixels.dataProvider?.data)
        defer { withExtendedLifetime(bytes) {} }
        let raw = try #require(CFDataGetBytePtr(bytes))
        func value(_ x: Int, _ y: Int) -> UInt8 { raw[y * pixels.bytesPerRow + x * 4] }
        #expect((185...190).contains(value(16, 24))) // linear light compositing, half white
        #expect(value(52, 24) == 0) // transparent half of the overlay
        #expect(value(16, 100) == 0)
        #expect(value(100, 24) == 0)
    }

    @Test func captionPreservesOldOriginAndPositionsTheWholeBlock() throws {
        let input = try Self.still()
        let id = CreativeImage.caption
        var node = try imageTool(id)
        node.parameters["y"] = .decimal(0.5)
        func render() throws -> Data {
            try WorkflowImageProcessor.process(input, operationID: id, parameters: node.parameters).data
        }
        let top = try render()
        node.parameters.removeValue(forKey: "verticalAnchor")
        try WorkflowRegistry.standard.validate(node)
        #expect(try render() == top)
        node.parameters["verticalAnchor"] = .decimal(0.5)
        let middle = try render()
        #expect(middle != top)
        node.parameters["verticalAnchor"] = .decimal(1)
        let bottom = try render()
        #expect(bottom != middle && bottom != top)
    }

    @Test func captionRejectsInvalidAttributes() throws {
        for (key, invalid) in ["color": WorkflowScalar.text("#+FFFFF"), "x": .decimal(.nan),
                               "size": .integer(0), "alignment": .text("diagonal"), "font": .text("!missing"),
                               "text": .text("   ")] {
            var p = try imageTool(CreativeImage.caption).parameters
            p[key] = invalid
            #expect(throws: WorkflowImageProcessorError.self) {
                try WorkflowImageProcessor.process(Self.still(), operationID: CreativeImage.caption, parameters: p)
            }
        }
    }
}
#endif
