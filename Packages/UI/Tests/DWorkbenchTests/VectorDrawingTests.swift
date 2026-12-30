import DMedia
import DInference
@testable import DWorkbench
import Foundation
import Testing

struct VectorDrawingTests {
    private func image(_ body: String) -> Data {
        Data("""
        <svg viewBox="0 0 160 80" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" onload="never()">
        \(body)
        </svg>
        """.utf8)
    }

    @Test func retainsLocalPaintAndPathButNotActiveContentOrLinks() throws {
        let bytes = image("""
        <defs><linearGradient id="red"><stop offset="0" stop-color="#fff"/><stop offset="100%" stop-color="red"/></linearGradient></defs>
        <script>never()</script><style>never()</style><image href="https://invalid.example/a"/>
        <foreignObject><g><rect width="3" height="4" fill="#888"/></g></foreignObject>
        <use xlink:href="file:///private/a.svg"/>
        <a href="https://invalid.example/b"><path d="M0 0L1 2"/></a>
        <g transform="translate(5 2) scale(1.5)">
        <path d="M0&#10;0L80 0L80 40z" fill="url(#red)" stroke="url(&#x68;ttps://invalid.example/x)" onclick="never()"/>
        <circle cx="10" cy="10" r="5" style="fill:url(file:///bad)"/>
        </g>
        """)
        let clean = try VectorDrawing(sanitizing: bytes)
        let text = String(decoding: clean.data, as: UTF8.self)
        #expect(clean.width == 160 && clean.height == 80)
        for present in ["#fff", "url(#red)", "M0 0L80 0L80 40z", "translate(5 2) scale(1.5)", "<circle"] {
            #expect(text.contains(present))
        }
        for absent in ["script", "file:", "style", "onload", "onclick", "never", "https:", "xlink", "<use", "#888", "M0 0L1 2"] {
            #expect(!text.contains(absent))
        }
        let paint = try VectorDrawing(sanitizing: image("<circle r='4' fill='rgb(1e999,0,0)'/>"))
        #expect(!String(decoding: paint.data, as: UTF8.self).contains("1e999"))
        let again = try VectorDrawing(sanitizing: clean.data)
        #expect(again.data == clean.data)
    }

    @Test func malformedMarkupUnsafeGeometryAndResourceExpansionAreRejected() {
        let bad = [
            image("<path d='M0 0L1 1" + String(repeating: "Z", count: 65_536) + "'/>"),
            image("<path d='M0 0L1e999 5'/>"),
            image("<path d='M0 0Q1 2 3'/>"),
            image("<path d='M'/>"),
            image("<path d='M0 0L10 5' stroke-dasharray='1e999 1'/>"),
            Data("<svg width='1e-308' height='1e-308'><circle r='1'/></svg>".utf8),
            Data("<svg width='4' height='8' viewBox='0 0 1e-308 1'><circle r='1'/></svg>".utf8),
            image("<rect width='0' height='10'/>"),
            image("<circle r='1' transform='scale(1e999)'/>"),
            image("<g transform='scale(500)'><circle r='10' transform='scale(500)'/></g>"),
            image("<circle r='3' fill='url(#missing)'/>"),
            image("<script/>"),
            image("<svg><circle r='4'/></svg>"),
            image("<g>" + String(repeating: "<g>", count: 64) + "<circle r='4'/>" + String(repeating: "</g>", count: 65)),
            Data("<svg viewBox='0 0 100000 800'><rect width='9' height='4'/></svg>".utf8),
            Data("<!DOCTYPE svg [<!ENTITY xx SYSTEM 'file:///private/bad'>]><svg width='1' height='1'><circle r='1'/></svg>".utf8),
            Data(repeating: 32, count: VectorDrawing.maximumBytes + 1)
        ]
        for bytes in bad {
            #expect(throws: VectorDrawing.Failure.self) { try VectorDrawing(sanitizing: bytes) }
        }
    }

    @Test func implicitPathCommandsShareTheSameBudgetAsExplicitCommands() throws {
        let path = "M0 0H" + String(repeating: "1 2 ", count: 32_767) + "1"
        _ = try VectorDrawing(sanitizing: image("<path d='\(path)'/>"))
        #expect(throws: VectorDrawing.Failure.self) {
            try VectorDrawing(sanitizing: image("<path d='\(path) 2'/>"))
        }
    }

    @Test func sanitizedPublicationSurvivesReopenCopyAndExclusiveExport() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("Drawing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let project = root.appendingPathComponent("drawing.dproject")
        let store = try await ProjectStore.create(at: project, name: "Drawing")
        let raw = image("<path d='M2 2L20 30Z'/><script>never()</script>")
        let bytes = try VectorDrawing(sanitizing: raw).data
        #expect(raw != bytes)
        for operation in ["d.asset.import", "d.asset.explicit-copy"] {
            await #expect(throws: (any Error).self) {
                _ = try await store.publishWorkflowAsset(data: raw, mediaType: VectorDrawing.mediaType,
                    name: "Invalid", operationID: operation)
            }
        }
        let unrelated = InferenceRequest(model: .init(directory: root, revision: "fixture"),
                                         input: .text(.init(prompt: "unrelated")))
        await #expect(throws: (any Error).self) {
            _ = try await store.publishWorkflowAsset(data: raw, mediaType: VectorDrawing.mediaType,
                name: "Not a text result", operationID: "test.drawing", request: unrelated)
        }
        #expect(await store.snapshot().assets.isEmpty)
        let published = try await store.publishWorkflowAsset(data: raw, mediaType: VectorDrawing.mediaType,
            name: "Drawing", operationID: "test.drawing")
        let ref = published.record.reference
        #expect(ref.kind == .vector)
        let registry = WorkflowRegistry.standard
        var source = try #require(registry.operation("d.asset.reference")).definition.makeNode()
        source.assetReference = ref
        let preview = try #require(registry.operation(WorkflowAssetContainer.previewID)).definition.makeNode()
        let export = try #require(registry.operation("d.asset.export")).definition.makeNode()
        let graph = WorkflowGraph(nodes: [source, preview, export], connections: [
            .init(sourceNode: source.id, targetNode: preview.id),
            .init(sourceNode: preview.id, targetNode: export.id)
        ])
        #expect(registry.inferredContainerKinds(in: graph)[preview.id] == [.vector])
        try registry.validate(graph)
        var bitmap = preview
        bitmap.parameters["kind"] = .text("image")
        #expect(throws: (any Error).self) {
            try registry.validate(WorkflowGraph(nodes: [source, bitmap], connections: [.init(sourceNode: source.id, targetNode: bitmap.id)]))
        }
        #expect(try await store.workflowData(ref) == bytes)
        try await store.close()
        let reopened = try await ProjectStore.open(at: project)
        #expect(try await reopened.readOnlyAsset(id: ref.assetID).data == bytes)
        let second = try await ProjectStore.create(at: root.appendingPathComponent("copy.dproject"), name: "Copy")
        let otherParent = try await reopened.publishWorkflowAsset(data: Data("parent".utf8), mediaType: "text/plain",
            name: "parent", operationID: "test.fixture").record.reference
        let child = try await reopened.publishWorkflowAsset(data: Data("child".utf8), mediaType: "text/plain",
            name: "child", parents: [otherParent, ref], operationID: "test.fixture").record.reference
        await #expect(throws: (any Error).self) { _ = try await second.copyWorkflowAsset(child, from: reopened, forChat: true) }
        #expect(await second.snapshot().assets.isEmpty)
        let copy = try await second.copyWorkflowAsset(ref, from: reopened)
        #expect(ref.sha256 == copy.sha256 && ref.projectID != copy.projectID && copy.kind == .vector)
        #expect(try await second.copyWorkflowAsset(ref, from: reopened) == copy)
        let revision = await second.snapshot().revision
        try await second.verifyAssetLocation(copy.assetID)
        #expect(await second.snapshot().revision == revision)
        let library = root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await second.collectAsset(copy.assetID, to: library) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
        let output = root.appendingPathComponent("export.svg")
        try await second.export(assetID: copy.assetID, to: output)
        #expect(try Data(contentsOf: output) == bytes)
        try Data("keep".utf8).write(to: output)
        await #expect(throws: (any Error).self) { try await second.export(assetID: copy.assetID, to: output) }
        #expect(try Data(contentsOf: output) == Data("keep".utf8))
        let receipt = try await reopened.exportWorkflowAssets([ref], name: "drawing", exportID: UUID(), directory: root)
        #expect(receipt.names == ["1.svg", "recipe.json"])
        try await second.close()
        try raw.write(to: project.appendingPathComponent(published.asset.relativePath))
        await #expect(throws: (any Error).self) { _ = try await reopened.workflowData(ref) }
        let other = root.appendingPathComponent("rejected.svg")
        await #expect(throws: (any Error).self) { try await reopened.export(assetID: ref.assetID, to: other) }
        #expect(!FileManager.default.fileExists(atPath: other.path))
        try await reopened.close()
    }
}
