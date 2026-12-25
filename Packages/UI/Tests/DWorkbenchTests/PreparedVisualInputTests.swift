import CryptoKit
import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Model visual input preparation")
struct PreparedVisualInputTests {
    @Test(arguments: [VideoPhotoFixture.jpeg, .displayP3, .transparent])
    func mismatchedSuffixUsesVerifiedPNGAndNeverOwnsTheSource(_ photo: VideoPhotoFixture) async throws {
        try await withFixture { fixture in
            let bytes = try photo.data()
            let type = photo.mediaType
            let metadata = try ImageReferencePixels.originalImageMetadata(bytes, mediaType: type)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let source = fixture.directory.appendingPathComponent(type == "image/png" ? "file.jpg" : "file.png")
            try bytes.write(to: source)
            let prepared = try await PreparedVisualInput.make(bytes, mediaType: type, metadata: metadata,
                url: source, sourceSHA256: digest)
            defer { prepared.removeIfOwned() }
            let image = prepared.reference
            try image.validate()
            #expect(image.url != source && image.url.pathExtension == "png")
            let actual = try Data(contentsOf: image.url)
            let expected = try WorkflowImageProcessor.videoFrame(bytes, mediaType: type, metadata: metadata,
                targetWidth: try #require(metadata.width), targetHeight: try #require(metadata.height))
            #expect(image.width == expected.metadata.width && image.height == expected.metadata.height)
            #expect(image.byteCount == UInt64(actual.count))
            #expect(image.contentSHA256 == SHA256.hash(data: actual).map { String(format: "%02x", $0) }.joined())
            #expect(actual == expected.data)
            prepared.removeIfOwned()
            #expect(!FileManager.default.fileExists(atPath: image.url.path))
            #expect(try Data(contentsOf: source) == bytes)

            let compatible = fixture.directory.appendingPathComponent(type == "image/png" ? "file.PNG" : "file.JPEG")
            try bytes.write(to: compatible)
            let borrowed = try await PreparedVisualInput.make(bytes, mediaType: type, metadata: metadata,
                url: compatible, sourceSHA256: digest)
            #expect(borrowed.reference.url == compatible && borrowed.reference.contentSHA256 == digest)
            borrowed.removeIfOwned()
            #expect(try Data(contentsOf: compatible) == bytes)
        }
    }

    @Test func exclusiveWriterPreservesReplacement() async throws {
        try await withFixture { fixture in
            let url = fixture.directory.appendingPathComponent("owned.png")
            let file = try OwnedVisualPNG(try VideoPhotoFixture.transparent.data(), at: url)
            #expect(throws: (any Error).self) { try OwnedVisualPNG(Data(), at: url) }
            let replacement = Data("replacement".utf8)
            try replacement.write(to: url, options: .atomic)
            file.removeIfOwned()
            #expect(try Data(contentsOf: url) == replacement)
        }
    }

    @Test func orderedPreviewAndWorkflowKeepHEICUntilTheConsumerFinishes() async throws {
        try await withFixture { fixture in
            let store = try await ProjectStore.create(at: fixture.project, name: "HEIC")
            let bytes = try VideoPhotoFixture.heic.data()
            let ref = try await store.publishWorkflowAsset(data: bytes, mediaType: "image/heic",
                name: "portrait.heic", operationID: "d.asset.import").record.reference
            try await Self.exerciseServices(store: store, ref: ref)
            #expect(try await store.workflowData(ref) == bytes)
            try await store.close()
        }
    }

    @MainActor private static func exerciseServices(store: ProjectStore, ref: WorkflowAssetReference) async throws {
        let engine = VisualInputEngine()
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, previewTextTemplate: { _, text in
            try await engine.inspect(text)
            throw CancellationError()
        })
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: store.rootURL, revision: identity),
                  backendID: "fixture", operationID: WorkflowModelRoutes.qwen35,
                  textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 4096,
                                        profile: TextExecutionCapability.qwen35VLMProfile))
        }
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        let chat = ChatController(store: store) { service }
        await chat.load()
        let sessionID = try chat.newSession()
        try chat.updateConfiguration(node, sessionID: sessionID)
        _ = try await chat.addAttachment(ref, name: "portrait.heic", sessionID: sessionID)
        try chat.updateDraft("describe", sessionID: sessionID)
        await #expect(throws: CancellationError.self) {
            _ = try await chat.previewTemplate(sessionID: sessionID)
        }
        let preview = try #require(await engine.seen.first)
        #expect(!FileManager.default.fileExists(atPath: preview.url.path))
        try await chat.flush()
        try service.beginPlan()
        node.parameters["task"] = .text("describe")
        let inputs: [String: WorkflowValue] = ["images": .asset(ref)]
        let context = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: inputs, graphID: UUID())
        await #expect(throws: CancellationError.self) { _ = try await service.executeCall(context) }
        let seen = await engine.seen
        try #require(seen.count == 2)
        #expect(seen[1].url != preview.url && seen[1].contentSHA256 == preview.contentSHA256)
        #expect(!FileManager.default.fileExists(atPath: seen[1].url.path))
    }
}

private actor VisualInputEngine: InferenceEngine {
    private(set) var seen: [TextImageReference] = []

    func inspect(_ text: TextRequest) throws {
        let image = try #require(text.allImages.first)
        try image.validate()
        let bytes = try Data(contentsOf: image.url)
        #expect(bytes.starts(with: PNGFixture.signature))
        #expect(image.width == 64 && image.height == 128)
        #expect(image.byteCount == UInt64(bytes.count))
        #expect(image.contentSHA256 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        seen.append(image)
    }

    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        guard case .text(let text) = request.input else { throw WorkflowIssue("Expected text") }
        try inspect(text)
        let image = try #require(text.allImages.first)
        return .init(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {}, outcome: {
            #expect(FileManager.default.fileExists(atPath: image.url.path))
            return .cancelled
        })
    }
}
