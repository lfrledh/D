import DMLXBackend
import DCore
import DInference
import Foundation

extension PackVideoEngine: EngineFactory {
    public static var engineID: String { registeredEngine.id }
    public static var package: EnginePackageLayout? { .externalVideo }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        guard let engine = context.resources else { return [] }
        return try context.models.filter(\.offered).map { model in
            guard let name = model.executionNamespace, let profile = ExternalVideoExecutionProfile(rawValue: name),
                  profile.modelIdentity == model.executionRevision else {
                throw InferenceFailure.inputIntegrityChanged("Unrecognized video execution profile")
            }
            let backend = try ExternalVideoBackend(configuration: .init(profile: profile,
                pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                h3Executable: profile == .h3BF16Full ? engine.tool("h3") : nil,
                h3Shader: profile == .h3BF16Full ? engine.tool("h3_shaders.metal") : nil, artifactDirectory: context.artifacts,
                accessBootstrapRoot: engine.accessRoot, timeoutSeconds: 43_200,
                confirmDeployment: engine.confirmUnchanged))
            return .init(backend) { model, _ in try await backend.validateModel(at: model.directory) }
        }
    }
}
