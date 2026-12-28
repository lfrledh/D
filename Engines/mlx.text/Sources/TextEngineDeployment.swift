import DMLXBackend
import DCore
import DInference
import Foundation

extension TextEngine: EngineFactory {
    public static var engineID: String { descriptor.id }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let backend = try MLXTextBackend(configuration: .init(maximumPromptTokens: 32768, maximumOutputTokens: 8192),
                                         observer: context.observer)
        return [.init(backend, capability: .text(backend.executionCapability)) { reference, _ in
            let input = TextRequest(prompt: "Registration", maxTokens: 256,
                execution: .init(profile: backend.executionCapability.profile, maximumPromptTokens: 2048))
            _ = try await backend.inspectForRegistration(InferenceRequest.freeze(model: reference, input: .text(input)))
            return reference
        }]
    }
}

extension TextEngine: EngineCommandProvider {
    package static var command: EngineCommand {
        .text(profile: TextExecutionCapability.qwen2Profile) { try MLXTextBackend(configuration: $0, observer: $1) }
    }
}
