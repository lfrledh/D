import DMLXBackend
import DInference
import Foundation

/// The application retains the installed model lease while this CPU-only operation runs.
public enum ChatTemplatePreviewProvider {
    public static func preview(model: ModelReference, request: TextRequest) async throws -> TextTemplatePreview {
        // The public preview has no backend instance. Use the selected prompt ceiling,
        // or the VLM default, while retaining the model's own context admission.
        let capability = TextExecutionCapability(
            maximumPromptTokens: request.execution?.maximumPromptTokens ?? 32_768,
            maximumOutputTokens: max(8_192, request.maxTokens), profile: TextExecutionCapability.qwen35VLMProfile)
        let inventory = try QwenVLMModelInventory.inspect(
            InferenceRequest.freeze(model: model, input: .text(request)), capability: capability)
        return try await preview(inventory: inventory, request: request)
    }

    static func preview(inventory: QwenVLMModelInventory, request: TextRequest) async throws -> TextTemplatePreview {
        let tokenizer = try await LocalTokenizerLoader(fileSet: inventory.fileSet,
            chatTemplateOverride: request.chatTemplateOverride,
            hasTools: !(request.tools ?? []).isEmpty).loadLocal(from: inventory.directory)
        let context = try QwenMessageMapping.context(for: request.thinking, modelSize: inventory.size)
        let (source, rendered, ids) = try tokenizer.preview(
            messages: QwenMessageMapping.messages(request), tools: QwenMessageMapping.tools(request.tools),
            additionalContext: context)
        return TextTemplatePreview(sourceTemplate: source, renderedTemplate: rendered,
            templateTokenIDs: ids, diagnostics: [
                "CPU template expansion only; image and video markers are placeholders, not final media-expanded tokens."
            ])
    }
}
