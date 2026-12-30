import DFlux2Support
import DMLXBackend
import DCore
import DInference
import Foundation

extension DevImageEngine: EngineFactory {
    public static var engineID: String { descriptor.id }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let backend = try MLXFluxDevBackend(configuration: .init(artifactDirectory: context.artifacts, profile: .flux2Dev))
        return [.init(backend, capability: .image(backend.executionCapability, reference: nil),
                      cleanup: { try await backend.cleanupUnpublishedArtifacts() }) { model, _ in
            try await backend.validateModel(at: model.directory)
        }]
    }
}
