import DMLXBackend
import DCore
import DInference
import Foundation

extension MusicEngine: EngineFactory {
    public static var engineID: String { descriptor.id }
    public static var package: EnginePackageLayout? { .mrt2Music }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        guard let engine = context.resources else { return [] }
        let backend = try MLXMRT2Backend(configuration: .init(
            pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
            vendorDirectory: engine.vendorDirectory, modelManifest: engine.modelManifest,
            artifactDirectory: context.artifacts, accessBootstrapRoot: engine.accessRoot,
            confirmDeployment: engine.confirmUnchanged))
        return [.init(backend, capability: .audio(backend.executionCapability)) { reference, _ in
            let audio = AudioRequest(prompt: "Model registration", seed: 42, noteSequence: .init(durationFrames: 100, notes: nil))
            _ = try await backend.inspectForRegistration(InferenceRequest.freeze(model: reference, input: .audio(audio)))
            return reference
        }]
    }
}
