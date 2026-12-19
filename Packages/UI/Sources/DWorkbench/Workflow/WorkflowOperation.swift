import DInference
import Foundation

public enum WorkflowOperationResult: Sendable, Equatable {
    case outputs([String: WorkflowValue])
    case reviewText(WorkflowAssetReference)
    case choose([WorkflowCandidate])
    case reviewValue(WorkflowValue)
    case humanTask(WorkflowHumanTask)
}
public struct WorkflowExecutionContext: Sendable {
    public let address: WorkflowExecutionAddress?
    public let graphID: UUID?
    public let node: WorkflowNode
    public let stepID: UUID
    public let inputs: [String: WorkflowValue]
    public let retryCandidates: [WorkflowCandidate]?
    public let recoveringBoundStep: Bool
    public init(node: WorkflowNode, stepID: UUID, inputs: [String: WorkflowValue], retryCandidates: [WorkflowCandidate]? = nil, address: WorkflowExecutionAddress? = nil, graphID: UUID? = nil,
                recoveringBoundStep: Bool = false) {
        self.recoveringBoundStep = recoveringBoundStep
        self.address = address; self.graphID = graphID
        self.node = node; self.stepID = stepID; self.inputs = inputs; self.retryCandidates = retryCandidates
    }
}

/// Explicit application services supplied by the project owner; no View or global current page.
@MainActor public protocol WorkflowOperationServices: AnyObject {
    func transformAudio(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func readData(_ reference: WorkflowAssetReference) async throws -> Data
    func generateLanguage(task: String, content: String?, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func readLanguageEnd(_ reference: WorkflowAssetReference) async throws -> WorkflowLanguageEnd?
    func readLanguageResponse(_ reference: WorkflowAssetReference) async throws -> TextResponse?
    func generateMusic(_ request: AudioRequest, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func generateACE(context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func generateVideo(context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func analyzePitch(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func publishMedia(_ data: Data, mediaType: String, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func readText(_ reference: WorkflowAssetReference) async throws -> String
    func readInputText(_ reference: WorkflowAssetReference) async throws -> String
    func verifyAsset(_ reference: WorkflowAssetReference) async throws
    func resolveLibrarySources(_ sources: [WorkflowLibrarySource]) async throws -> [WorkflowValue]
    func publishText(_ text: String, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func rewriteText(_ text: String, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func generateImages(prompt: String, reference: WorkflowAssetReference?, context: WorkflowExecutionContext) async throws -> [WorkflowCandidate]
    func transformImage(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
    func export(_ value: WorkflowValue, context: WorkflowExecutionContext) async throws -> WorkflowExportReceipt
}

public struct WorkflowOperation: Sendable {
    public let definition: WorkflowOperationDefinition
    public let validate: @Sendable (WorkflowNode) throws -> Void
    public let validateResolvedInputs: @Sendable (WorkflowNode, [String: WorkflowValue]) throws -> Void
    public let execute: @MainActor @Sendable (WorkflowExecutionContext, any WorkflowOperationServices) async throws -> WorkflowOperationResult
    public init(definition: WorkflowOperationDefinition,
                validate: @escaping @Sendable (WorkflowNode) throws -> Void = { _ in },
                validateResolvedInputs: @escaping @Sendable (WorkflowNode, [String: WorkflowValue]) throws -> Void = { _, _ in },
                execute: @escaping @MainActor @Sendable (WorkflowExecutionContext, any WorkflowOperationServices) async throws -> WorkflowOperationResult) {
        self.definition = definition; self.validate = validate; self.validateResolvedInputs = validateResolvedInputs; self.execute = execute
    }
}

/// Older test/host implementations remain explicit about unsupported new services.
extension WorkflowOperationServices {
    /// Raw inspection and archival must retain the original bytes. Model and
    /// processing inputs may take only a completed, non-tool answer.
    func readInputText(_ reference: WorkflowAssetReference) async throws -> String {
        if let end = try await readLanguageEnd(reference), end.interrupted {
            throw WorkflowIssue("Interrupted response", code: "partial.inspectionOnly")
        }
        guard let response = try await readLanguageResponse(reference) else {
            return try await readText(reference)
        }
        guard response.finishReason == .stop, response.toolCalls.isEmpty, let answer = response.finalText,
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkflowIssue("Response has no completed answer", code: "workflow.issue.responseNeedsInspection")
        }
        return answer
    }

    public func resolveLibrarySources(_ sources: [WorkflowLibrarySource]) async throws -> [WorkflowValue] {
        throw WorkflowIssue("This host cannot resolve saved workflow values.", code: "workflow.validation.savedValueResolutionUnavailable")
    }
    public func readLanguageEnd(_ reference: WorkflowAssetReference) async throws -> WorkflowLanguageEnd? { nil }
    public func readLanguageResponse(_ reference: WorkflowAssetReference) async throws -> TextResponse? { nil }
    public func transformAudio(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference { throw WorkflowIssue("此入口尚未提供音频转换。", code: "workflow.issue.audioConversionUnavailable") }
    public func readData(_ reference: WorkflowAssetReference) async throws -> Data { throw WorkflowIssue("此入口尚未提供媒体读取。", code: "workflow.issue.mediaReadUnavailable") }
    public func generateLanguage(task: String, content: String?, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference { throw WorkflowIssue("此入口尚未提供语言生成。", code: "workflow.issue.languageGenerationUnavailable") }
    public func generateMusic(_ request: AudioRequest, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference { throw WorkflowIssue("此入口尚未提供受控音乐生成。", code: "workflow.issue.conditionedMusicUnavailable") }
    public func generateACE(context: WorkflowExecutionContext) async throws -> WorkflowAssetReference { throw WorkflowIssue("此入口尚未提供ACE实现。", code: "workflow.issue.aceEntryUnavailable") }
    public func generateVideo(context: WorkflowExecutionContext) async throws -> WorkflowAssetReference { throw WorkflowIssue("此入口尚未提供 T2V。", code: "workflow.issue.t2vUnavailable") }
    public func analyzePitch(_ reference: WorkflowAssetReference, context: WorkflowExecutionContext) async throws -> WorkflowAssetReference { throw WorkflowIssue("此入口尚未提供音高识别。", code: "workflow.issue.pitchUnavailable") }
    public func publishMedia(_ data: Data, mediaType: String, parents: [WorkflowAssetReference], context: WorkflowExecutionContext) async throws -> WorkflowAssetReference { throw WorkflowIssue("此入口尚未提供媒体发布。", code: "workflow.issue.mediaPublicationUnavailable") }
}
