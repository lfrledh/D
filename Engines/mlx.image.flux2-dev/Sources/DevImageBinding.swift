import DMLXBackend
import DInference
import Foundation

public typealias MLXFluxDevBackend = NativeEngineHost<DevImageEngine>

public extension NativeEngineHost where Implementation == DevImageEngine {
    static var revision: String { LocalFluxDevInventory.revision }
    var executionCapability: ImageExecutionCapability { implementation.executionCapability }

    init(configuration: MLXImageBackendConfiguration,
         observer: @escaping @Sendable (MLXLifecycleEvent) async -> Void = { _ in }) throws {
        let engine = try DevImageEngine(configuration: configuration, observer: observer)
        try self.init(implementation: engine, id: DevImageEngine.id, directory: configuration.artifactDirectory) { request, models in
            try NativeImageParameters.project(request, models: models, defaultRevision: LocalFluxDevInventory.revision,
                                              configuration: configuration)
        }
    }

    func validateModel(at directory: URL) async throws -> ModelReference {
        try await implementation.validateModel(at: directory)
    }
    func cleanupUnpublishedArtifacts() async throws {
        try await implementation.cleanupUnpublishedArtifacts()
    }
}

extension DevImageEngine {
    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(configuration.artifactDirectory, model: model.directory)
        let manifest = try LocalFluxDevInventory.Manifest.bundled()
        guard declaration.engine.id == Self.id, declaration.revision == model.revision,
              declaration.repository == manifest.repository, declaration.files.count == manifest.files.count,
              declaration.engine.config == ["quantized": .bool(false), "maximumTextTokens": .int(Int64(executionCapability.maximumTextTokens))],
              declaration.memory == ["baseBytes": 137438953472, "basePixels": 262144, "workspaceBytes": 1073741824,
                                     "layerWeightBuffers": 3, "stageStateBytes": 64, "attentionBytes": 16],
              declaration.files.allSatisfy({ item in
                  manifest.files.contains { file in
                      item.path == file.path && item.size == file.size && item.sha256 == file.digest &&
                      (item.digestAlgorithm == .gitBlobSHA1) == (file.digestAlgorithm == "git-blob-sha1")
                  }
              }) else { throw InferenceFailure.inputIntegrityChanged("Image manifest changed") }
        let seal = try ModelExecutionSeal.capture(model, backend: Self.descriptor, names: manifest.files.map(\.path))
        return .init(seal: seal.token, retainedBytes: manifest.files.reduce(0) { $0 + $1.size },
                     requiredFreeBytes: 0, needsCopy: false)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        try declaration.residency.map { mode in
            let image = try NativeImageParameters.arguments(job.invocation, residency: mode)
            let inventory = try LocalFluxDevInventory.inspect(.init(model: job.model, input: .image(image)))
            return EngineEstimate(method: mode == .low ? .layered : nil, version: 1,
                                  resources: .init(peakBytes: inventory.estimatedPeakBytes))
        }
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        // Neither residency creates weights. No converter is registered.
        throw InferenceFailure.invalidRequest("No image conversion step")
    }
}
