import DMLXBackend
import DCore
import DInference
import Foundation

extension VisionTextEngine: EngineFactory {
    public static var textPreview: EngineTextPreview? {
        { try await ChatTemplatePreviewProvider.preview(model: $0, request: $1) }
    }

    public static var engineID: String { descriptor.id }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let backend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: context.artifacts,
            maximumPromptTokens: 262144, maximumOutputTokens: 262144), observer: context.observer)
        return [.init(backend, capability: .text(backend.executionCapability)) { reference, spec in
            try await backend.checkInstallation(reference, against: spec)
            return reference
        }]
    }
}
