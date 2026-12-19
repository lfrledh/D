import Foundation

/// Signed modules may opt into a separate contract without implicitly
/// accepting any of the built-in chat, sampling or template dialects.
public struct TextModulePolicy: Codable, Equatable, Sendable {
    public let operation: String
    public let contextTokens: Int
    public let orderedMessages: Bool
    public let layered: Bool

    public init(operation: String, contextTokens: Int, orderedMessages: Bool, layered: Bool) {
        self.operation = operation
        self.contextTokens = contextTokens
        self.orderedMessages = orderedMessages
        self.layered = layered
    }

    public var profile: ExecutionProfileReference {
        .init(identifier: "text.module." + operation, revision: 1)
    }
}

/// Supported text execution contract.
/// Model installation and machine admission remain separate host concerns.
public struct TextExecutionCapability: Codable, Equatable, Sendable {
    public static let qwen2Profile = ExecutionProfileReference(identifier: "qwen2-text", revision: 1)
    public static let qwen35VLMProfile = ExecutionProfileReference(identifier: "qwen35-vlm", revision: 1)

    public let profile: ExecutionProfileReference
    public let maximumPromptTokens: Int
    public let maximumOutputTokens: Int
    public let contract: ExecutionContractDescription
    public let module: TextModulePolicy?

    public init(maximumPromptTokens: Int, maximumOutputTokens: Int,
                profile: ExecutionProfileReference = Self.qwen2Profile, module: TextModulePolicy? = nil) {
        self.module = module
        self.profile = profile
        self.maximumPromptTokens = maximumPromptTokens
        self.maximumOutputTokens = maximumOutputTokens
        contract = ExecutionContractDescription(
            operationID: "text.generate",
            inputRoles: profile == Self.qwen35VLMProfile ? [.prompt, .image, .video] : [.prompt],
            outputRole: .text,
            controlFidelity: .approximate)
    }

    public var supportsOrderedMessages: Bool { module?.orderedMessages ?? (profile == Self.qwen35VLMProfile) }

    public func validate(_ request: TextRequest) throws {
        _ = try resolve(request)
    }

    /// Resolves the immutable per-request prompt budget. Legacy requests without a
    /// selection retain the capability's host-configured prompt limit.
    public func resolvedPromptTokens(for request: TextRequest) throws -> Int {
        try resolve(request)
    }

    private func resolve(_ request: TextRequest) throws -> Int {
        try request.validateConversation()
        if let module {
            guard profile == module.profile, !module.operation.isEmpty,
                  module.contextTokens >= 2,
                  maximumPromptTokens > 0, maximumPromptTokens < module.contextTokens,
                  maximumOutputTokens > 0, maximumOutputTokens < module.contextTokens,
                  let execution = request.execution, execution.profile == profile,
                  execution.maximumPromptTokens > 0, execution.maximumPromptTokens <= maximumPromptTokens,
                  request.maxTokens > 0, request.maxTokens <= maximumOutputTokens,
                  execution.maximumPromptTokens <= module.contextTokens - request.maxTokens,
                  request.temperature.isFinite, request.temperature >= 0, request.temperature <= 2,
                  request.topP.isFinite, request.topP > 0, request.topP <= 1,
                  request.loadingStrategy != .ssdLayered || module.layered,
                  request.messages == nil || (module.orderedMessages && request.messages?.allSatisfy({
                      $0.role != .tool && $0.toolCalls == nil && $0.reasoningContent == nil && $0.toolCallID == nil
                  }) == true),
                  request.images == nil, request.video == nil, !request.hasVisualInput,
                  request.visualProcessing == nil, request.tools == nil, request.thinking == nil,
                  request.seed == nil, request.chatTemplateOverride == nil, request.topK == nil,
                  request.minP == nil, request.presencePenalty == nil, request.repetitionPenalty == nil else {
                throw InferenceFailure.invalidRequest("Unsupported text module request or execution contract.")
            }
            try request.validateSampling()
            return execution.maximumPromptTokens
        }
        guard profile == Self.qwen2Profile || profile == Self.qwen35VLMProfile else {
            throw InferenceFailure.invalidRequest("Unsupported text execution capability profile.")
        }
        if let override = request.chatTemplateOverride {
            guard profile == Self.qwen35VLMProfile else {
                throw InferenceFailure.invalidRequest("This text profile does not support a chat template override.")
            }
            guard !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  override.utf8.count <= 65_536 else {
                throw InferenceFailure.invalidRequest("Chat template override must contain text and be at most 64 KiB UTF-8.")
            }
        }
        let ceiling = profile == Self.qwen35VLMProfile ? 262_144 : 32_768
        let outputCeiling = profile == Self.qwen35VLMProfile ? 262_144 : 8_192
        guard (1...ceiling).contains(maximumPromptTokens),
              (1...outputCeiling).contains(maximumOutputTokens) else {
            throw InferenceFailure.invalidRequest("Invalid text execution capability limits.")
        }
        if profile == Self.qwen2Profile &&
            (request.hasVisualInput || request.messages != nil || request.tools != nil ||
             request.thinking != nil || request.seed != nil) {
            throw InferenceFailure.invalidRequest("The selected text profile does not accept conversation, visual or Qwen controls.")
        }
        if profile == Self.qwen35VLMProfile {
            if request.visualProcessing != nil, request.allImages.isEmpty, request.allVideos.isEmpty {
                throw InferenceFailure.invalidRequest("Visual processing requires an image or video source.")
            }
            if request.images != nil && request.images!.isEmpty {
                throw InferenceFailure.invalidRequest("Supplied images cannot be empty.")
            }
            for image in request.allImages { try image.validate() }
            for video in request.allVideos { try video.validate() }
            try request.visualProcessing?.validate()
        }
        try request.validateSampling()
        guard request.maxTokens > 0, request.maxTokens <= maximumOutputTokens,
              request.temperature.isFinite, request.temperature >= 0,
              request.topP.isFinite, request.topP > 0, request.topP <= 1 else {
            throw InferenceFailure.invalidRequest("Text request exceeds the selected execution capability.")
        }
        guard let selection = request.execution else { return maximumPromptTokens }
        guard selection.profile == profile else {
            throw InferenceFailure.invalidRequest(
                "Unsupported text execution profile \(selection.profile.identifier) revision \(selection.profile.revision).")
        }
        guard selection.maximumPromptTokens > 0,
              selection.maximumPromptTokens <= maximumPromptTokens else {
            throw InferenceFailure.invalidRequest("Invalid per-request prompt token limit.")
        }
        return selection.maximumPromptTokens
    }
}
