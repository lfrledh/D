import DFlux2Support
import DMLXBackend
import DCore
import DInference
import Foundation

extension KleinEngine: EngineFactory {
    public static var engineID: String { descriptor.id }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let backend = try MLXImageBackend(configuration: .init(artifactDirectory: context.artifacts,
            profile: .scalableKlein4B), observer: context.observer)
        return [.init(backend, capability: .image(backend.executionCapability, reference: ImageExecutionCapability.referenceKlein4B.profile),
                      cleanup: { try await backend.cleanupUnpublishedArtifacts() }) { model, spec in
            if spec.revision == LocalImageModelInventory.revision {
                let capability = backend.executionCapability
                let input = ImageRequest(prompt: "Model registration", width: 512, height: 512, steps: capability.steps,
                                         guidanceScale: capability.guidanceScale, seed: 0, executionProfile: capability.profile)
                _ = try await backend.inspectForRegistration(InferenceRequest.freeze(model: model, input: .image(input)))
                return model
            }
            return try await backend.validateModel(at: model.directory, revision: spec.revision)
        }]
    }
}

extension KleinEngine: EngineCommandProvider {
    package static var command: EngineCommand {
        .image(profiles: [.verified512, .scalableKlein4B]) { configuration, observer in
            let backend = try MLXImageBackend(configuration: configuration, observer: observer)
            return (backend, { try await backend.cleanupUnpublishedArtifacts() })
        }
    }
}
