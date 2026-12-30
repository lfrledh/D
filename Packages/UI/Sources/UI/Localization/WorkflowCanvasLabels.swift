import DWorkbench
import SwiftUI

/// Labels used by canvas, fields and localized model descriptions.
enum WorkflowCanvasPresentation {
    @MainActor static func kind(_ kind: WorkflowDataKind, language: UILanguageStore?) -> String {
        workflowText(language, "workflow.kind.\(kind.rawValue)", fallback: kind.rawValue)
    }

    /// A readable summary only; the full kinds remain the compatibility contract.
    @MainActor static func portSummary(_ port: WorkflowPortDefinition, language: UILanguageStore?) -> String {
        let count = Set(port.kinds).count
        let types: String
        if Set(port.kinds) == Set(WorkflowDataKind.allCases) {
            types = workflowText(language, "workflow.port.anySupported")
        } else if count > 3 {
            types = workflowText(language, "workflow.port.typeCount", arguments: ["count": String(count)])
        } else {
            return portDetail(port, language: language)
        }
        let requirement = workflowText(language, port.required ? "workflow.port.required" : "workflow.port.optional", fallback: port.required ? "必选" : "可选")
        return workflowText(language, "workflow.port.detail", arguments: ["kinds": types, "requirement": requirement])
    }

    @MainActor static func portDetail(_ port: WorkflowPortDefinition, language: UILanguageStore?) -> String {
        let kinds = port.kinds.map { kind($0, language: language) }.joined(separator: "/")
        let requirement = port.required
            ? workflowText(language, "workflow.port.required")
            : workflowText(language, "workflow.port.optional")
        return workflowText(
            language,
            "workflow.port.detail",
            fallback: "{kinds} · {requirement}",
            arguments: ["kinds": kinds, "requirement": requirement]
        )
    }

    @MainActor static func operationTitle(
        _ definition: WorkflowOperationDefinition,
        language: UILanguageStore?
    ) -> String {
        return workflowText(language, "workflow.operation.\(definition.id).title", fallback: definition.title)
    }

    @MainActor static func operationDetail(
        _ definition: WorkflowOperationDefinition,
        language: UILanguageStore?
    ) -> String {
        workflowText(language, "workflow.operation.\(definition.id).detail", fallback: definition.detail)
    }

    /// The executor publishes a temporary review value outside declared ports.
    /// Declared labels, including a custom tool's own "preview" output, win.
    @MainActor static func resultTitle(node: WorkflowNode, definition: WorkflowOperationDefinition?,
                                       port: String, status: WorkflowStepStatus, language: UILanguageStore?) -> String {
        let declared = definition?.outputs.first { $0.id == port }
        if port == "preview", declared == nil, status == .waiting || status == .rejected,
           let interaction = definition?.interaction,
           [.textReview, .candidateReview, .containerReview].contains(interaction) {
            return workflowText(language, "baseline02.library.preview")
        }
        return portTitle(operationID: node.operationID, portID: port, fallback: declared?.title ?? port,
                         input: false, language: language)
    }

    @MainActor static func portTitle(
        operationID: String,
        port: WorkflowPortDefinition,
        input: Bool,
        language: UILanguageStore?
    ) -> String {
        portTitle(operationID: operationID, portID: port.id, fallback: port.title,
                  input: input, language: language)
    }

    @MainActor static func portTitle(
        operationID: String,
        portID: String,
        fallback: String,
        input: Bool,
        language: UILanguageStore?
    ) -> String {
        // A published tool's ports belong to its exact version's interface.
        // Common IDs such as "input" must not overwrite its registered labels.
        if operationID == "d.control.invoke" { return fallback }
        let direction = input ? "input" : "output"
        return workflowText(
            language,
            "workflow.operation.\(operationID).\(direction).\(portID)",
            fallback: fallback
        )
    }

    @MainActor static func statusTitle(_ status: WorkflowStepStatus, language: UILanguageStore?) -> String {
        workflowText(language, "workflow.stepStatus.\(status.rawValue)", fallback: status.title)
    }
}

extension WorkflowCanvasPresentation {
    @MainActor static func choiceTitle(
        operationID: String? = nil, fieldID: String, value: String, language: UILanguageStore?
    ) -> String {
        let fallback = sharedChoiceTitle(fieldID: fieldID, value: value, language: language)
        guard let operationID, !value.isEmpty else { return fallback }
        return workflowText(language, "workflow.operation.\(operationID).field.\(fieldID).choice.\(value)", fallback: fallback)
    }

    @MainActor private static func sharedChoiceTitle(fieldID: String, value: String, language: UILanguageStore?) -> String {
        if ["thinking", "preserveThinking", "reasoningEffort"].contains(fieldID),
           ["model", "on", "off", "low", "medium", "high", "xhigh"].contains(value) {
            return workflowText(language, "chat.configurationValue." + value)
        }
        if fieldID == "memoryStrategySelection" {
            return workflowText(language, value == "automatic" ? "memory.automatic" : "memory.fixed")
        }
        if fieldID == "mode" {
            switch value {
            case "generate": return workflowText(language, "workflow.audioMode.generate")
            case "variation": return workflowText(language, "workflow.audioMode.variation")
            case "inpaint": return workflowText(language, "workflow.audioMode.inpaint")
            default: return value
            }
        }
        switch (fieldID, value) {
        case ("alignment", "left"): return workflowText(language, "creative.choice.alignment.left")
        case ("alignment", "center"): return workflowText(language, "creative.choice.alignment.center")
        case ("alignment", "right"): return workflowText(language, "creative.choice.alignment.right")
        case ("shortMusic", "once"): return workflowText(language, "creative.choice.shortMusic.once")
        case ("shortMusic", "loop"): return workflowText(language, "creative.choice.shortMusic.loop")
        case ("locale", "en-US"): return workflowText(language, "creative.choice.locale.en-US")
        case ("locale", "zh-CN"): return workflowText(language, "creative.choice.locale.zh-CN")
        default: break
        }
        guard fieldID == "loadingStrategy" else { return value }
        if value == "automatic" { return workflowText(language, "memory.automatic") }
        if value == "resident" { return workflowText(language, "memory.resident") }
        if value == "ssdLayered" { return workflowText(language, "memory.layered") }
        guard value == "staged" else { return value }
        return workflowText(language, "workflow.loading.staged")
    }

    @MainActor static func fieldTitle(
        operationID: String,
        field: WorkflowFieldDefinition,
        language: UILanguageStore?
    ) -> String {
        if ["loadingStrategy", "memoryStrategySelection"].contains(field.id) { return workflowText(language, "memory.loading") }
        return workflowText(language, "workflow.operation.\(operationID).field.\(field.id)", fallback: field.title)
    }

    @MainActor static func fieldHelp(operationID: String, field: WorkflowFieldDefinition, language: UILanguageStore?) -> String? {
        guard field.id == "referenceAutoFit" || field.id == "thinkingBudgetTokens" else { return nil }
        return workflowText(language, "workflow.operation.\(operationID).field.\(field.id).help")
    }

}
