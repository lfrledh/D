#if DEBUG
@testable import DInference
#else
import DInference
#endif
import DMLXBackend
import Flux2
import Foundation
import ImageIO
import MLX
import Testing
@testable import DAdapterTurbo

private final class TestBundle: NSObject {}

@Suite(.serialized)
struct TurboComponentTests {
    private func loadMetalLibrary() throws {
        // SwiftPM's command-line host dlopens the test bundle. Locate its own
        // compiled Metal resource before creating the first device array.
        let bundle = Bundle(for: TestBundle.self)
        let library = try #require(bundle.resourceURL?.appendingPathComponent(
            "mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"))
        try #require(FileManager.default.isReadableFile(atPath: library.path))
        try bundle.loadAndReturnError()
    }

    @Test func offeredExactlyOnceInBothApplicationCatalogs() throws {
        let catalog = try SignedEngineIndex.catalog.get()
        let models = catalog.models.filter { $0.engine.id == TurboEngine.engineID }
        let spec = try #require(models.first { $0.id == "z-image-turbo" })
        let packed = try #require(models.first { $0.id == "z-image-turbo-dit-q4" })
        #expect(models.count == 2)
        #expect(packed.files == spec.files && packed.revision == spec.revision)
        #expect(packed.workflowRevision != spec.workflowRevision)
        #expect(packed.residency == [.full] && packed.manualLowMemoryMethod == nil && !packed.allowsCommand)
        #expect(spec.offered && spec.extensionTrial == nil && !spec.allowsCommand)
        #if DEBUG
        let trials = catalog.forExtensionTrial
        #expect(trials.models.filter { $0.id == spec.id && $0.offered }.count == 1)
        #expect(trials.models.filter { $0.id == packed.id && $0.offered }.count == 1)
        #expect(trials.engines.filter { $0.id == spec.engine.id }.count == 1)
        #endif
        #expect(spec.preparation.isEmpty && spec.manualLowMemoryMethod == .layered)
        let release = catalog.projection(includingDevelopment: false)
        #expect(release.models.filter { $0.id == spec.id && $0.offered }.count == 1)
        #expect(release.engines.filter { $0.id == spec.engine.id }.count == 1)
        #expect(spec.files.count == 19 && spec.files.reduce(UInt64(0)) { $0 + $1.size } == 32_848_305_533)
        let host = try TurboEngine.install(.init(models: models, artifacts: FileManager.default.temporaryDirectory,
            budget: 12 << 30, resources: nil, localConfiguration: nil, observer: { _ in }))
        let adapter = try #require(host.first)
        #expect(adapter.models == models)
        #expect(adapter.backend.descriptor.capabilities == [.imageGeneration])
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

    /// Exercise an isolated declaration without changing its shipping offer flag.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_TURBO_WEIGHTS"] != nil))
    func realGeneration() async throws {
        try loadMetalLibrary()
        let env = ProcessInfo.processInfo.environment
        let source = URL(fileURLWithPath: try #require(env["D_TEST_TURBO_WEIGHTS"]), isDirectory: true)
        let destination = URL(fileURLWithPath: try #require(env["D_TEST_TURBO_OUTPUT"]), isDirectory: true)
        let catalog = try SignedEngineIndex.catalog.get()
        let release = catalog.projection(includingDevelopment: false)
        let precision = env["D_TEST_TURBO_PRECISION"] ?? "original"
        try #require(["original", "dit-q4"].contains(precision))
        let packed = precision == "dit-q4"
        let side = try #require(Int(env["D_TEST_TURBO_SIDE"] ?? "512"))
        try #require([512, 1024].contains(side))
        let variant = packed ? "z-image-turbo-dit-q4" : "z-image-turbo"
        #if DEBUG
        let available = packed ? catalog.forExtensionTrial : release
        #else
        let available = release
        #endif
        let spec = try #require(available.models.first { $0.id == variant && $0.offered })
        let engine = TurboEngine(root: destination)
        let model = ModelReference(directory: source, revision: spec.executionRevision, installationID: UUID())
        let requestID = UUID()
        let call = try spec.invocation(for: .image, inputs: ["prompt": [.text(try #require(env["D_TEST_TURBO_PROMPT"]))]],
            parameters: ["seed": .number(42), "width": .number(Decimal(side)), "height": .number(Decimal(side))],
            method: packed ? nil : .layered, outputDirectory: destination)
        let budget: UInt64 = 12 << 30
        let request = try InferenceRequest.freeze(id: requestID, model: model, input: .declared(call), memoryBudgetBytes: budget)
        let snapshot = try await engine.inspect(model, residency: packed ? .full : .low, declaration: spec)
        let job = try EngineJob(request: request, declaration: spec, seal: snapshot.seal)
        let estimates = try await engine.estimate(job, declaration: spec)
        let resident = try #require(estimates.first(where: { $0.method == nil }))
        if packed {
            try #require(estimates.count == 1 && resident.resources.peakBytes == 12_794_777_856)
            try #require(resident.resources.peakBytes <= budget)
        } else {
            let layered = try #require(estimates.first(where: { $0.method == .layered }))
            try #require(layered.resources.peakBytes <= budget)
            try #require(resident.resources.peakBytes > budget)
        }
        let start = ContinuousClock.now
        let result: InferenceResult
        do {
            result = try await engine.run(job, declaration: spec) { _ in }
            print("generation", start.duration(to: .now), "peak", Memory.peakMemory)
            await engine.release()
        } catch {
            await engine.release()
            throw error
        }
        try #require(result.metadata["modelID"] == variant)
        let url = try #require(result.artifacts.first?.url)
        print("artifact", url.lastPathComponent)
        let data = try Data(contentsOf: url)
        #expect(data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        let sourceImage = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(sourceImage, 0,
            [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
        #expect(image.width == side && image.height == side)
        #expect(CGImageSourceGetStatusAtIndex(sourceImage, 0) == .statusComplete)
    }

    @Test func packedDiffusionProjectionMatchesIndependentAffineExpansion() throws {
        try loadMetalLibrary()
        let values = (0..<(64 * 256)).map { i in Float(i % 31 - 15) / 21 }
        let w = MLXArray(values, [64, 256])
        let packed = try TurboFlow.Packed(w)
        let ints = packed.words.asArray(UInt32.self)
        let scales = packed.scales.asArray(Float.self), biases = packed.biases.asArray(Float.self)
        let expanded = values.indices.map { i -> Float in
            let q = (ints[i / 8] >> ((i % 8) * 4)) & 15
            return Float(q) * scales[i / 64] + biases[i / 64]
        }
        for count in [1, 64] {
            let x = MLXArray((0..<(count * 256)).map { Float($0 % 5 - 2) / 5 }, [count, 256])
            let ref = matmul(x, MLXArray(expanded, w.shape).T)
            let y = try packed.project(x)
            #expect(y.shape == [count, 64] && all(isFinite(y)).item(Bool.self))
            #expect(abs(y - ref).max().item(Float.self) < 0.0001)
        }
        #expect(packed.bytes == 64 * 256 * 5 / 8)
        #expect(throws: InferenceFailure.self) { try packed.project(MLXArray.zeros([1, 128])) }
        #expect(throws: InferenceFailure.self) { try TurboFlow.Packed(MLXArray.zeros([1, 63])) }
    }

    @Test func scheduleAndMalformedRequests() throws {
        let values = try TurboFlow.sigmas(steps: 9)
        #expect(values.count == 10 && values.first == 1 && values.suffix(2).allSatisfy { $0 == 0 })
        #expect(throws: InferenceFailure.self) { try TurboFlow.sigmas(steps: 1) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_TURBO_COMPONENTS"] != nil))
    func components() throws {
        let path = try #require(ProcessInfo.processInfo.environment["D_TEST_TURBO_COMPONENTS"])
        try loadMetalLibrary()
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
        let (_, stagedText) = try TurboFlow.encode(prompt, from: root, files: files, limit: 64,
                                                    dtype: .float32, layered: true)
        try check("text", stagedText)
        #expect(all(stagedText .== text).item(Bool.self))
        let weights = try loadArrays(url: root.appendingPathComponent("denoiser.safetensors"))
        let flow = TurboFlow(weights: weights, shape: .init(axes: [4, 6, 6], heads: 4, layers: 2, refiners: 1))
        #expect(throws: InferenceFailure.self) {
            try flow.predict(MLXArray.zeros([1, 16, 7, 12]), caption: flow.caption(text), sigma: 0.5)
        }
        let sigma = try TurboFlow.sigmas(steps: 9)
        try check("sigma", MLXArray(sigma))
        // Feed each component the reference at its input boundary to isolate errors.
        let x = try #require(values["x"])
        try check("denoised", flow.predict(x, caption: flow.caption(#require(values["text"])), sigma: sigma[3]))
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let part = "transformer/diffusion_pytorch_model.safetensors"
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("transformer"),
                                                 withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: root.appendingPathComponent("denoiser.safetensors"),
                                         to: staging.appendingPathComponent(part))
        let stream = try TurboFlow.layered(from: staging, files: Flux2FileSet(paths: [part]), shape: flow.shape)
        let predicted = try stream.predict(x, caption: stream.caption(#require(values["text"])), sigma: sigma[3])
        try check("denoised", predicted)
        let full = try flow.predict(x, caption: flow.caption(#require(values["text"])), sigma: sigma[3])
        #expect(all(predicted .== full).item(Bool.self))
        let originalText = try #require(values["text"])
        let cached = try stream.caption(originalText)
        var latent = x
        for (start, end) in zip(sigma, sigma.dropFirst()) {
            let direct = try flow.predict(latent, caption: flow.caption(originalText), sigma: start)
            let held = try stream.predict(latent, caption: cached, sigma: start)
            #expect(all(direct .== held).item(Bool.self))
            latent = TurboFlow.advance(latent, prediction: held, from: start, to: end)
            MLX.eval(latent)
        }
        let distinct = try stream.predict(x, caption: stream.caption(-originalText), sigma: sigma[3])
        #expect(!all(predicted .== distinct).item(Bool.self))
        #expect(try all(predicted .== stream.predict(x, caption: cached, sigma: sigma[3])).item(Bool.self))
        try FileManager.default.removeItem(at: staging.appendingPathComponent(part))
        #expect(throws: (any Error).self) { try stream.predict(x, caption: cached, sigma: sigma[3]) }
        let next = try TurboFlow.advance(x, prediction: #require(values["denoised"]), from: sigma[3], to: sigma[4])
        try check("stepped", next)
        let rgb = try TurboFlow.decode(#require(values["stepped"]), from: root, files: files, dtype: .float32)
        try check("rgb", rgb)
    }
}
