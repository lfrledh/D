import DMLXBackend
import DInference
import Foundation

public typealias MLXImageBackend = NativeEngineHost<KleinEngine>

public extension NativeEngineHost where Implementation == KleinEngine {
    static var fullRevision: String { LocalImageModelInventory.fullRevision }
    var executionCapability: ImageExecutionCapability { implementation.executionCapability }

    init(configuration: MLXImageBackendConfiguration,
         observer: @escaping @Sendable (MLXLifecycleEvent) async -> Void = { _ in }) throws {
        let engine = try KleinEngine(configuration: configuration, observer: observer)
        try self.init(implementation: engine, id: KleinEngine.id, directory: configuration.artifactDirectory) { request, models in
            try NativeImageParameters.project(request, models: models, defaultRevision: LocalImageModelInventory.revision,
                                              configuration: configuration)
        }
    }

    func validateModel(at directory: URL, revision: String) async throws -> ModelReference {
        try await implementation.validateModel(at: directory, revision: revision)
    }
    func cleanupUnpublishedArtifacts() async throws {
        try await implementation.cleanupUnpublishedArtifacts()
    }
    internal static func executionProfileMetadata(_ profile: ExecutionProfileReference) -> [String: String] {
        NativeImageParameters.executionProfileMetadata(profile)
    }
}

extension KleinEngine {
    static let id = "mlx.image.flux2-klein"
    static let descriptor = BackendDescriptor(id: id, version: "1", capabilities: [.imageGeneration])

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(configuration.artifactDirectory, model: model.directory)
        let manifest = try LocalImageModelInventory.Manifest.bundled(revision: model.revision)
        guard declaration.engine.id == Self.id, declaration.revision == model.revision,
              declaration.repository == manifest.repository, declaration.files.count == manifest.files.count,
              declaration.engine.config["maximumTextTokens"] == .int(Int64(executionCapability.maximumTextTokens)),
              declaration.engine.config["quantized"] == .bool(SignedImageResources.bundles[manifest.revision]?.q8 == true),
              declaration.memory == ["baseBytes": 8589934592, "basePixels": 262144, "workspaceBytes": 1073741824],
              declaration.files.allSatisfy({ item in
                  manifest.files.contains { file in
                      item.path == file.path && item.size == file.size && item.sha256 == file.sha256 &&
                      (item.digestAlgorithm == .gitBlobSHA1) == (file.algorithm == "git-blob-sha1")
                  }
              }) else { throw InferenceFailure.inputIntegrityChanged("Image manifest changed") }
        let seal = try ModelExecutionSeal.capture(model, backend: Self.descriptor, names: manifest.files.map(\.path))
        return .init(seal: seal.token, retainedBytes: manifest.files.reduce(0) { $0 + $1.size },
                     requiredFreeBytes: 0, needsCopy: false)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        try declaration.residency.map { mode in
            let image = try NativeImageParameters.arguments(job.invocation, residency: mode)
            let inventory = try LocalImageModelInventory.inspect(model: job.model, image: image, profile: configuration.profile)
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
