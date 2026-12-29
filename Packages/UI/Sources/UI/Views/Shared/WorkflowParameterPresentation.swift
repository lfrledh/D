import DWorkbench
import DInference
import Foundation

/// Stable field IDs only; unknown future fields remain visible. Required ports stay outside disclosure.
enum WorkflowParameterPresentation {
    /// New-node defaults do not change the meaning of a missing field in a saved node.
    /// Project the existing execution fallback without migrating or editing that node.
    static func value(_ field: WorkflowFieldDefinition, node: WorkflowNode) -> WorkflowScalar {
        if let value = node.parameters[field.id] { return value }
        if field.id == "thinking" { return .text("model") }
        if field.id == "thinkingBudgetTokens", let output = node.parameters["maximumOutputTokens"] {
            return output
        }
        if field.id == "memoryStrategySelection",
           ExternalVideoExecutionProfile.allCases.contains(where: { WorkflowVideoRecipe(profile: $0).operationID == node.operationID }) {
            return .text("fixed")
        }
        if field.id == "loadingStrategy" {
            if WorkflowModelRoutes.isImage(node.operationID),
               case .choice(let methods) = field.kind, methods.contains("staged") { return .text("staged") }
            if WorkflowModelRoutes.isLanguage(node.operationID)
                || ["d.text.rewrite", "d.video.generate"].contains(node.operationID)
                || WorkflowModelRoutes.isArchivedMusicOperation(node.operationID) {
                return .text("resident")
            }
        }
        return field.defaultValue
    }
    static func isVisible(_ field: WorkflowFieldDefinition, node: WorkflowNode, hasReferenceImages: Bool = false,
                          selection: String? = nil) -> Bool {
        if field.id == "thinking" { return WorkflowModelRoutes.allowsThinkingField(for: node, selection: selection) }
        if DeclaredFieldRules.hides(field.id, on: node) { return false }
        if field.id == "referenceAutoFit" { return hasReferenceImages }
        guard !["projectImageProfile", "projectImageProfileRevision"].contains(field.id) else { return false }
        return field.id != "streamWeights" || node.parameters["memoryStrategySelection"]?.string != "automatic"
    }
    static let advanced: Set<String> = ["temperature", "topP", "topK", "seed", "guidance", "steps",
        "memoryBudgetGiB", "loadingStrategy", "messagesJSON", "toolsJSON", "thinking", "reasoningEffort",
        "preserveThinking", "chatTemplateOverride", "repetitionPenalty"]
}
