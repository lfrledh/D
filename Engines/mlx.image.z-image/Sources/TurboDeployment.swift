#if DEBUG || D_EXTENSION_QA
import DInference
import DMLXBackend
import Foundation

extension TurboEngine: EngineFactory {
    public static var engineID: String { descriptor.id }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let engine = TurboEngine(root: context.artifacts)
        let host = try NativeEngineHost(implementation: engine, id: engineID, directory: context.artifacts,
                                        defaultBudget: context.budget) { request, _ in
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        return [.init(host, cleanup: { try await engine.cleanup() }) { model, spec in
            _ = try await engine.inspect(model, residency: .full, declaration: spec)
            return model
        }]
    }
}
#endif
