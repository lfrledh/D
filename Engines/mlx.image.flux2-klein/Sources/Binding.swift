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
            guard case .image(let image) = request.input else {
                throw InferenceFailure.unsupportedCapability(request.input.capability)
            }
            let revision = request.model.revision ?? LocalImageModelInventory.revision
            guard let model = models.first(where: { $0.revision == revision && $0.offered }) else {
                throw InferenceFailure.invalidRequest("Unsupported image model revision.")
            }
            let capability = try configuration.profile.resolvedCapability(for: image)
            let references = try image.resolvedReferences()
            var ports: [String: [EngineInputValue]] = ["prompt": [.text(image.prompt)]]
            if !references.isEmpty { ports["references"] = references.map(EngineInputValue.rgb) }
            return try model.invocation(for: .image, inputs: ports, parameters: [
                "width": .number(Decimal(image.width)), "height": .number(Decimal(image.height)),
                "steps": .number(Decimal(image.steps)), "guidance": .number(Decimal(Double(image.guidanceScale))),
                "seed": .number(Decimal(image.seed)), "executionProfile": .text(capability.profile.identifier)
            ], method: request.explicitLowMemoryMethod, outputDirectory: configuration.artifactDirectory)
        }
    }

    func validateModel(at directory: URL, revision: String) async throws -> ModelReference {
        try await implementation.validateModel(at: directory, revision: revision)
    }
    func cleanupUnpublishedArtifacts() async throws {
        try await implementation.cleanupUnpublishedArtifacts()
    }
    internal static func executionProfileMetadata(_ profile: ExecutionProfileReference) -> [String: String] {
        KleinEngine.executionProfileMetadata(profile)
    }
}

extension KleinEngine {
    static let id = "mlx.image.flux2-klein"
    static let descriptor = BackendDescriptor(id: id, version: "1", capabilities: [.imageGeneration])

    /// This is the final set of arguments for the MLX functions, independent of
    /// the document/CLI representation and shared by estimation and execution.
    static func arguments(_ call: EngineInvocation, residency: EngineResidency) throws -> ImageRequest {
        func integer(_ key: String) throws -> Int {
            guard case .number(let value)? = call.parameters[key], let n = Int(value.description) else {
                throw InferenceFailure.invalidRequest(key)
            }
            return n
        }
        guard call.task == .image, call.method == nil || call.method == .layered,
              case .text(let prompt)? = call.inputs["prompt"]?.first, let seed = call.seed,
              case .number(let scale)? = call.parameters["guidance"],
              case .text(let profile)? = call.parameters["executionProfile"],
              Set(call.parameters.keys) == ["width", "height", "steps", "guidance", "executionProfile"] else {
            throw InferenceFailure.invalidRequest("Invalid image arguments")
        }
        let references = try call.inputs["references"]?.map { item -> ImageReference in
            guard case .rgb(let value) = item else { throw InferenceFailure.invalidRequest("Expected frozen RGB") }
            return value
        }
        return try ImageRequest(prompt: prompt, width: integer("width"), height: integer("height"),
            steps: integer("steps"), guidanceScale: NSDecimalNumber(decimal: scale).floatValue, seed: seed,
            executionProfile: .init(identifier: profile), referenceImages: references,
            loadingStrategy: residency == .low ? .ssdLayered : .staged)
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(configuration.artifactDirectory, model: model.directory)
        let manifest = try LocalImageModelInventory.Manifest.bundled(revision: model.revision)
        guard declaration.engine.id == Self.id, declaration.revision == model.revision,
              declaration.repository == manifest.repository, declaration.files.count == manifest.files.count,
              declaration.engine.config["maximumTextTokens"] == .int(Int64(executionCapability.maximumTextTokens)),
              declaration.engine.config["quantized"] == .bool(LocalImageModelInventory.kleinBundles[manifest.revision]?.q8 == true),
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
            let image = try Self.arguments(job.invocation, residency: mode)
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
