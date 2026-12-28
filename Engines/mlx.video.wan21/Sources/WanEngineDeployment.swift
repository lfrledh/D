import DMLXBackend
import DCore
import DInference
import Foundation

extension WanEngine: EngineFactory {
    public static var engineID: String { descriptor.id }
    public static var package: EnginePackageLayout? { .video }

    public static func conversion(resources: EngineResources, workspace: URL) throws -> EngineConversion? {
        guard let script = resources.preparationScript else { return nil }
        let preparer = try WanModelPreparation(configuration: .init(
            pythonExecutable: resources.pythonExecutable, providerScript: script,
            accessBootstrapRoot: resources.accessRoot))
        return { id, revision, source, destination in
            try resources.confirmUnchanged()
            try await preparer.prepare(modelID: id, revision: revision, source: source, destination: destination)
        }
    }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        guard let engine = context.resources else { return [] }
        let backend = try MLXVideoBackend(configuration: .init(
            pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
            artifactDirectory: context.artifacts, memoryLimitBytes: context.budget,
            accessBootstrapRoot: engine.accessRoot, confirmDeployment: engine.confirmUnchanged))
        return [.init(backend, capability: .video(backend.executionCapability)) { reference, _ in
            let video = VideoRequest(prompt: "Model registration", negativePrompt: "", width: 832, height: 480,
                frameCount: 17, frameRate: .init(numerator: 16), steps: 50, guidanceScale: 6, scheduleShift: 8, seed: 42,
                executionProfile: backend.executionCapability.profile)
            try backend.executionCapability.validate(video)
            _ = try await backend.estimate(InferenceRequest.freeze(model: reference, input: .video(video)))
            return reference
        }]
    }
}

extension WanEngine: EngineCommandProvider {
    package static var command: EngineCommand {
        .video(revision: VideoBackendConfiguration.revision, profile: VideoBackendConfiguration.profile) {
            python, script, directory, budget, timeout in
            try MLXVideoBackend(configuration: .init(pythonExecutable: python, providerScript: script,
                artifactDirectory: directory, memoryLimitBytes: budget, timeoutSeconds: timeout))
        }
    }
}
