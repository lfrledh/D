import DCore
import DInference
import DMLXBackend
import Flux2
import Foundation
import MLX

/// Full and layered execution read the same immutable BF16/F32/BF16 components.
public actor TurboEngine: ModelEngine {
    static let descriptor = BackendDescriptor(id: "mlx.image.z-image", version: "1", capabilities: [.imageGeneration])
    private let root: URL
    private var active = false
    private var token: UUID?
    private var publications = TurboPublications()
    private static let changed = InferenceFailure.inputIntegrityChanged("Image model files or configuration changed")

    init(root: URL) { self.root = root }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration spec: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(root, model: model.directory)
        guard spec.residency.contains(residency), spec.engine.id == Self.descriptor.id,
              spec.executionRevision == model.revision, spec.files.count == 19 else { throw Self.changed }
        if spec.engine.config["diffusionBits"] != nil {
            guard spec.residency == [.full], spec.manualLowMemoryMethod == nil,
                  spec.engine.config == ["maximumTextTokens": .int(512), "shift": .int(3),
                                         "diffusionBits": .int(4), "groupSize": .int(64)],
                  spec.memory == ["baseBytes": 4_204_843_264, "workspaceBytes": 8_589_934_592,
                                  "encoderResident": 777_917_440, "encoderLayer": 201_861_632,
                                  "denoiserResident": 3_890_270_464, "maximumMatrix": 157_286_400,
                                  "decoder": 167_639_366] else { throw Self.changed }
        } else {
            guard spec.residency == [.full, .low],
              spec.engine.config == ["maximumTextTokens": .int(512), "shift": .int(3)],
              spec.memory == ["baseBytes": 32_848_305_533, "workspaceBytes": 8_589_934_592,
                              "encoderResident": 777_917_440, "encoderLayer": 201_861_632,
                              "denoiserResident": 47_409_408, "denoiserLayer": 723_641_344,
                              "decoder": 167_639_366] else {
                throw Self.changed
            }
        }
        let seal = try ModelExecutionSeal.capture(model, backend: Self.descriptor, names: spec.files.map(\.path))
        return EngineInspection(seal: seal.token, retainedBytes: spec.files.reduce(0) { $0 + $1.size },
                                requiredFreeBytes: 0, needsCopy: false)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No preparation step")
    }

    private struct Settings {
        let width, height: Int
        let prompt: String
        let seed: UInt64

        init(_ input: EngineInvocation) throws {
            guard input.task == .image, input.method == nil || input.method == .layered, input.inputs.count == 1,
                  let prompts = input.inputs["prompt"], prompts.count == 1, case .text(let prompt) = prompts[0],
                  let seed = input.seed, input.parameters["guidance"] == .number(0),
                  input.parameters["steps"] == .number(9),
                  case .number(let width) = input.parameters["width"], let w = Int(width.description),
                  case .number(let height) = input.parameters["height"], let h = Int(height.description),
                  (256...1024).contains(w), (256...1024).contains(h), w % 16 == 0, h % 16 == 0 else {
                throw TurboEngine.changed
            }
            self.width = w
            self.height = h
            self.seed = seed
            self.prompt = prompt
        }
    }

    public func estimate(_ job: EngineJob, declaration spec: EngineDeclaration) throws -> [EngineEstimate] {
        _ = try Settings(job.invocation)
        guard try inspect(job.model, residency: job.invocation.residency, declaration: spec).seal == job.seal else { throw Self.changed }
        // Largest live stage, allowing both an input buffer and the MLX array
        // for the layer being read. Keep the original full workspace allowance.
        let encoder: UInt64 = 777_917_440 + 2 * 201_861_632
        if spec.engine.config["diffusionBits"] != nil {
            guard job.invocation.method == nil else { throw Self.changed }
            let resident: UInt64 = 3_890_270_464 + 2 * 157_286_400
            return [.init(method: nil, version: 1, resources: .init(peakBytes: max(encoder, resident, 167_639_366) + 8_589_934_592))]
        }
        let denoiser: UInt64 = 47_409_408 + 2 * 723_641_344
        let largest = max(encoder, denoiser, 167_639_366)
        return [.init(method: nil, version: 1, resources: .init(peakBytes: 32_848_305_533 + 8_589_934_592)),
                .init(method: .layered, version: 1, resources: .init(peakBytes: largest + 8_589_934_592))]
    }

    private func generate(_ settings: Settings, at source: URL, files: Flux2FileSet, layered: Bool, q4: Bool) throws -> Data {
        let text = try TurboFlow.encode(settings.prompt, from: source, files: files, limit: 512, dtype: .bfloat16, layered: layered || q4).1
        if layered || q4 { Memory.clearCache() }
        let state = MLXRandom.RandomState(seed: settings.seed)
        var x = MLXRandom.normal([1, 16, settings.height / 8, settings.width / 8], key: state)
        let sigmas = try TurboFlow.sigmas(steps: 9)
        do {
            let flow: TurboFlow
            if q4 {
                flow = try .residentQ4(from: source, files: files)
            } else if layered {
                flow = try .layered(from: source, files: files, shape: .release)
            } else {
                var tensors: [String: MLXArray] = [:]
                for path in files.paths.sorted() where path.hasPrefix("transformer/") && path.hasSuffix(".safetensors") {
                    try Task.checkCancellation()
                    try tensors.merge(MLX.loadArrays(url: source.appendingPathComponent(path))) { _, _ in throw Self.changed }
                }
                flow = TurboFlow(weights: tensors, shape: .release)
            }
            let caption = try flow.caption(text)
            for (sigma, next) in zip(sigmas, sigmas.dropFirst()) {
                try Task.checkCancellation()
                let prediction = try flow.predict(x, caption: caption, sigma: sigma)
                x = TurboFlow.advance(x, prediction: prediction, from: sigma, to: next)
                MLX.eval(x)
                try flow.blocks?.verifyFileIdentities()
            }
        }
        try Task.checkCancellation()
        if layered || q4 { Memory.clearCache() }
        let rgb = try TurboFlow.decode(x, from: source, files: files, dtype: .bfloat16)
        guard rgb.shape == [1, 3, settings.height, settings.width], all(isFinite(rgb)).item(Bool.self) else {
            throw Self.changed
        }
        let bytes = round(clip(rgb[0] / 2 + 0.5, min: 0, max: 1) * 255)
            .transposed(1, 2, 0).reshaped(-1).asType(.uint8).asArray(UInt8.self)
        return try ImagePNG.encode(rgb: bytes, width: settings.width, height: settings.height)
    }

    public func run(_ job: EngineJob, declaration spec: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        guard !active, token == nil else { throw InferenceFailure.executionBusy(preparingModel: false) }
        guard spec.offered, job.model.installationID != nil, job.invocation.modelID == spec.id,
              let plan = try estimate(job, declaration: spec).first(where: { $0.method == job.invocation.method }),
              plan.resources.peakBytes <= job.memoryBudgetBytes else { throw Self.changed }
        let settings = try Settings(job.invocation)
        _ = try job.invocation.reservedTaskName(under: root, owner: job.id)
        active = true
        defer { active = false }
        let lease = UUID()
        try await MLXExecutionLease.shared.acquire(lease)
        token = lease
        Memory.peakMemory = 0
        let originalLimit = Memory.cacheLimit
        let q4 = spec.engine.config["diffusionBits"] != nil
        if q4 || job.invocation.method == .layered { Memory.cacheLimit = min(originalLimit, 256 << 20) }
        defer {
            Stream.gpu.synchronize()
            Stream.cpu.synchronize()
            Memory.cacheLimit = originalLimit
        }
        for file in spec.files { try EngineFileVerifier.verify(file, in: job.model.directory) }
        guard try inspect(job.model, residency: job.invocation.residency, declaration: spec).seal == job.seal else { throw Self.changed }
        let files = try Flux2FileSet(paths: Set(spec.files.map(\.path)))
        let data = try generate(settings, at: job.model.directory, files: files, layered: job.invocation.method == .layered, q4: q4)
        guard try inspect(job.model, residency: job.invocation.residency, declaration: spec).seal == job.seal else { throw Self.changed }
        try Task.checkCancellation()
        let transaction = try ImageArtifactTransaction(root: root, requestID: job.id, invocation: job.invocation)
        let artifact = try publications.publish(transaction, data: data, width: settings.width, height: settings.height)
        try await emit(.artifact(artifact))
        try Task.checkCancellation()
        return InferenceResult(artifacts: [artifact], metadata: ["modelID": spec.id, "mlxPeakBytes": String(Memory.peakMemory), "modelRevision": spec.revision,
            "modelRepository": spec.repository, "seed": String(settings.seed), "steps": "9",
            "width": String(settings.width), "height": String(settings.height), "guidanceScale": "0"])
    }

    public func release() async {
        guard !active, let owner = token else { return }
        active = true
        Flux2RuntimeResources.clearCaches()
        Stream.gpu.synchronize()
        Stream.cpu.synchronize()
        Memory.clearCache()
        await MLXExecutionLease.shared.relinquish(owner)
        token = nil
        active = false
    }

    func cleanup() throws {
        guard !active, token == nil else { throw InferenceFailure.executionBusy(preparingModel: false) }
        try publications.cleanup()
    }
}

/// A failed transaction remains owned until host cleanup. It does not own the compute lease.
struct TurboPublications {
    private var pending: [ImageArtifactTransaction] = []

    mutating func publish(_ transaction: ImageArtifactTransaction, data: Data,
                          width: Int, height: Int) throws -> ArtifactReference {
        pending.append(transaction)
        let artifact = try transaction.publish(data, width: width, height: height)
        pending.removeAll { $0 === transaction }
        return artifact
    }

    mutating func cleanup() throws {
        var first: Error?
        pending.removeAll { transaction in
            do { try transaction.cleanupUnpublished(); return true }
            catch { first = first ?? error; return false }
        }
        if let first { throw first }
    }
}
