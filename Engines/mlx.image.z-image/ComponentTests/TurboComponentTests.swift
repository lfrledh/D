import DInference
import DMLXBackend
import Flux2
import Foundation
import MLX
import Testing
@testable import DAdapterTurbo

private final class TestBundle: NSObject {}

@Suite(.serialized)
struct TurboComponentTests {
    @Test func signedButNotOffered() throws {
        let catalog = try SignedEngineIndex.catalog.get()
        let models = catalog.models.filter { $0.engine.id == TurboEngine.engineID }
        let spec = try #require(models.first)
        #expect(models.count == 1 && !spec.offered)
        #expect(spec.files.count == 19 && spec.files.reduce(UInt64(0)) { $0 + $1.size } == 32_848_305_533)
        let host = try TurboEngine.install(.init(models: models, artifacts: FileManager.default.temporaryDirectory,
            budget: 12 << 30, resources: nil, localConfiguration: nil, observer: { _ in }))
        let adapter = try #require(host.first)
        #expect(adapter.models == models)
        #expect(adapter.backend.descriptor.capabilities.isEmpty)
        #expect(throws: InferenceFailure.self) {
            try spec.invocation(for: .image, inputs: ["prompt": [.text("sun")]],
                                parameters: ["guidance": .number(1)], outputDirectory: FileManager.default.temporaryDirectory)
        }
    }

    @Test func failedPublicationDoesNotBlockTheNextOrDeleteItsResult() throws {
        let fm = FileManager.default
        let base = ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"].map { URL(fileURLWithPath: $0) }
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        var publications = TurboPublications()
        let id = UUID()
        let a = try ImageArtifactTransaction(root: dir, requestID: id)
        let png = try ImagePNG.encode(rgb: [88, 126, 45], width: 1, height: 1)
        do {
            _ = try publications.publish(a, data: png, width: 2, height: 1)
            Issue.record("Wrong dimensions published")
        } catch is InferenceFailure { }
        let b = try ImageArtifactTransaction(root: dir, requestID: id)
        let result = try publications.publish(b, data: png, width: 1, height: 1)
        try publications.cleanup()
        try publications.cleanup()
        #expect(!fm.fileExists(atPath: a.directory.path))
        #expect(try Data(contentsOf: result.url) == png)
    }

    @Test func scheduleAndMalformedRequests() throws {
        let values = try TurboFlow.sigmas(steps: 9)
        #expect(values.count == 10 && values.first == 1 && values.suffix(2).allSatisfy { $0 == 0 })
        #expect(throws: InferenceFailure.self) { try TurboFlow.sigmas(steps: 1) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_TURBO_COMPONENTS"] != nil))
    func components() throws {
        let path = try #require(ProcessInfo.processInfo.environment["D_TEST_TURBO_COMPONENTS"])
        // SwiftPM's command-line host dlopens the test bundle. Locate its own
        // compiled Metal resource before creating the first device array.
        let bundle = Bundle(for: TestBundle.self)
        let library = try #require(bundle.resourceURL?.appendingPathComponent(
            "mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"))
        try #require(FileManager.default.isReadableFile(atPath: library.path))
        try bundle.loadAndReturnError()
        let root = URL(fileURLWithPath: path)
        let files = try Flux2FileSet(paths: Set([
            "tokenizer/merges.txt", "tokenizer/vocab.json", "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json",
            "text_encoder/config.json", "text_encoder/model.safetensors", "vae/config.json",
            "vae/diffusion_pytorch_model.safetensors"
        ]))
        let values = try loadArrays(url: root.appendingPathComponent("reference.safetensors"))
        func check(_ name: String, _ actual: MLXArray, exact: Bool = false) throws {
            let expected = try #require(values[name])
            try #require(expected.shape == actual.shape)
            try #require(all(isFinite(expected)).item(Bool.self))
            let delta = abs(actual.asType(.float32) - expected.asType(.float32))
            let tolerance = exact ? MLXArray(Float(0)) : 1e-4 + 1e-3 * abs(expected.asType(.float32))
            let outside = (delta .> tolerance).sum().item(Int32.self)
            print("comparison", name, actual.shape, "peak", delta.max().item(Float.self), "outside", outside)
            #expect(all(isFinite(actual)).item(Bool.self))
            #expect(all(isFinite(delta)).item(Bool.self))
            #expect(outside == 0)
        }
        let prompt = "An orange boat on a quiet lake. 远山倒影"
        let (tokens, text) = try TurboFlow.encode(prompt, from: root, files: files, limit: 64, dtype: .float32)
        try check("inputIDs", tokens.inputIds, exact: true)
        try check("mask", tokens.attentionMask, exact: true)
        try check("text", text)
        let weights = try loadArrays(url: root.appendingPathComponent("denoiser.safetensors"))
        let flow = TurboFlow(weights: weights, shape: .init(axes: [4, 6, 6], heads: 4, layers: 2, refiners: 1))
        #expect(throws: InferenceFailure.self) {
            try flow.predict(MLXArray.zeros([1, 16, 7, 12]), text: text, sigma: 0.5)
        }
        let sigma = try TurboFlow.sigmas(steps: 9)
        try check("sigma", MLXArray(sigma))
        // Feed each component the reference at its input boundary to isolate errors.
        let x = try #require(values["x"])
        try check("denoised", flow.predict(x, text: #require(values["text"]), sigma: sigma[3]))
        let next = try TurboFlow.advance(x, prediction: #require(values["denoised"]), from: sigma[3], to: sigma[4])
        try check("stepped", next)
        let rgb = try TurboFlow.decode(#require(values["stepped"]), from: root, files: files, dtype: .float32)
        try check("rgb", rgb)
    }
}
