import DMLXBackend
import DCore
import DInference
import Foundation

extension PitchEngine: EngineFactory {
    public static var engineID: String { descriptor.id }
    public static var package: EnginePackageLayout? { .pitch }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        guard let engine = context.resources else { return [] }
        try engine.confirmUnchanged()
        let backend = try PitchAnalysisBackend(configuration: .init(pythonExecutable: engine.pythonExecutable,
            providerScript: engine.providerScript, bundledCore: engine.vendorDirectory.appendingPathComponent("core.py"),
            artifactDirectory: context.artifacts, accessBootstrapRoot: engine.accessRoot))
        return [.init(backend) { model, _ in
            try engine.confirmUnchanged()
            return try PitchAnalysisBackend.validateModel(at: model.directory)
        }]
    }
}
