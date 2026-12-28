import DMLXBackend
import DCore
import DInference
import Foundation

extension ACEEngine: EngineFactory {
    public static var engineID: String { descriptor.id }
    public static var package: EnginePackageLayout? { .aceMusic }

    public static func conversion(resources: EngineResources, workspace: URL) throws -> EngineConversion? {
        guard let script = resources.preparationScript else { return nil }
        let preparer = try ACEModelPreparation(configuration: .init(
            pythonExecutable: resources.pythonExecutable, providerScript: script,
            modelManifest: resources.modelManifest, vendorDirectory: resources.vendorDirectory,
            reusablePreparationRoot: workspace.appendingPathComponent("Tasks/PreparedACE-F32-v1"),
            accessBootstrapRoot: resources.accessRoot))
        return { id, revision, source, destination in
            try resources.confirmUnchanged()
            try await preparer.prepare(modelID: id, revision: revision, source: source, destination: destination)
        }
    }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        guard let engine = context.resources else { return [] }
        let backend = try ExternalACEBackend(configuration: .init(
            pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
            vendorDirectory: engine.vendorDirectory, modelManifest: engine.modelManifest,
            artifactDirectory: context.artifacts, accessBootstrapRoot: engine.accessRoot,
            confirmDeployment: engine.confirmUnchanged))
        return [.init(backend) { model, _ in try await backend.validateModel(at: model.directory) }]
    }
}
