import DInference
import DMLXBackend
import Foundation
import MLX
import MLXLMCommon
import MLXVLM

public actor GemmaEngine: ModelEngine {
    static let descriptor = BackendDescriptor(id: "mlx.vlm.gemma4", version: "1", capabilities: [.textGeneration])
    private let root: URL
    private var active = false
    private var token: UUID?
    private var snapshot: VisionInputSnapshot?
    private static var changed: InferenceFailure { .inputIntegrityChanged("Language installation changed") }

    public init(root: URL) { self.root = root }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration spec: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        guard residency == .full, spec.residency == [.full], spec.engine.id == Self.descriptor.id,
              spec.executionRevision == model.revision,
              spec.engine.config == ["groupSize": .int(64), "bits": .int(4), "layers": .int(48), "window": .int(1024)],
              spec.files.count == 9, let files = try LocalModelFileSet.resolve(spec.revision),
              files.files.count == spec.files.count, spec.files.allSatisfy({ files.files[$0.path] == $0.size }),
              spec.memory == ["baseBytes": 6773371194, "workspaceBytes": 3 << 30,
                              "slidingBytesPerToken": 327680, "globalBytesPerToken": 16384] else { throw Self.changed }
        try files.validateRequired(in: model.directory)
        let seal = try ModelExecutionSeal.capture(model, backend: Self.descriptor, names: spec.files.map(\.path))
        return EngineInspection(seal: seal.token, retainedBytes: 6_773_371_194,
                                requiredFreeBytes: 0, needsCopy: false)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No preparation step")
    }

    public func estimate(_ job: EngineJob, declaration spec: EngineDeclaration) throws -> [EngineEstimate] {
        guard job.invocation.modelID == spec.id, spec.engine.id == Self.descriptor.id else { throw Self.changed }
        let input = try GemmaInputs(job.invocation)
        return [.init(method: nil, version: 1, resources: .init(peakBytes: input.peak))]
    }

    public func run(_ job: EngineJob, declaration spec: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        guard !active, token == nil, snapshot == nil else {
            throw InferenceFailure.executionBusy(preparingModel: false)
        }
        let input = try GemmaInputs(job.invocation)
        // NativeEngineHost verifies command scope separately from installed applications.
        guard (job.model.installationID == nil ? spec.allowsCommand : spec.offered), job.invocation.modelID == spec.id,
              input.peak <= job.memoryBudgetBytes, let files = try LocalModelFileSet.resolve(spec.revision),
              try inspect(job.model, residency: .full, declaration: spec).seal == job.seal else { throw Self.changed }
        active = true
        defer { active = false }
        let lease = UUID()
        try await MLXExecutionLease.shared.acquire(lease)
        token = lease
        let oldLimit = Memory.cacheLimit
        Memory.cacheLimit = min(oldLimit, 256 << 20)
        Memory.peakMemory = 0
        defer {
            MLX.Stream.gpu.synchronize()
            MLX.Stream.cpu.synchronize()
            Memory.cacheLimit = oldLimit
        }
        for file in spec.files { try EngineFileVerifier.verify(file, in: job.model.directory) }
        guard try inspect(job.model, residency: .full, declaration: spec).seal == job.seal else { throw Self.changed }
        let frozen = try VisionInputSnapshot.freeze(images: input.images, videos: [],
                                                     in: root, modelDirectory: job.model.directory)
        snapshot = frozen
        var outcome: Result<InferenceResult, Error>
        do {
            let result = try await execute(job, spec: spec, files: files, input: input, frozen: frozen, emit: emit)
            outcome = .success(result)
        } catch {
            outcome = .failure(error)
        }
        do { try frozen.verifyOriginals() } catch { outcome = .failure(error) }
        do { try removeSnapshot() } catch {
            throw InferenceFailure.resourceCleanupUnconfirmed("Visual input snapshot retained: \(error.localizedDescription)")
        }
        let result = try outcome.get()
        try Task.checkCancellation()
        return InferenceResult(metadata: result.metadata.merging(["mlxPeakBytes": String(Memory.peakMemory)]) { _, v in v },
                               textResponse: result.textResponse)
    }

    private func execute(_ job: EngineJob, spec: EngineDeclaration, files: LocalModelFileSet, input: GemmaInputs,
                         frozen: VisionInputSnapshot, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try Task.checkCancellation()
        let factory = VLMModelFactory(typeRegistry: VLMTypeRegistry.shared,
                                      processorRegistry: VLMProcessorTypeRegistry.shared,
                                      modelRegistry: VLMRegistry.shared, fileSelection: files.selection)
        let random = MLXRandom.RandomState(seed: input.seed)
        let container = try await withRandomState(random) {
            try await factory.loadContainer(from: job.model.directory, using: LocalTokenizerLoader(fileSet: files))
        }
        guard try inspect(job.model, residency: .full, declaration: spec).seal == job.seal else { throw Self.changed }
        let result = try await withRandomState(random) {
            try await Self.generate(container, input: input, images: frozen.images.map(\.privateURL), emit: emit)
        }
        try Task.checkCancellation()
        guard try inspect(job.model, residency: .full, declaration: spec).seal == job.seal else { throw Self.changed }
        return result
    }

    public func release() async {
        guard !active, let lease = token else { return }
        active = true
        MLX.Stream.gpu.synchronize()
        MLX.Stream.cpu.synchronize()
        Memory.clearCache()
        await MLXExecutionLease.shared.relinquish(lease)
        token = nil
        active = false
    }

    private func removeSnapshot() throws {
        try snapshot?.removePrivateFiles()
        snapshot = nil
    }

    func cleanup() throws {
        guard !active, token == nil else { throw InferenceFailure.executionBusy(preparingModel: false) }
        try removeSnapshot()
    }
}
