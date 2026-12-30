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
    static func sharedChoiceKey(fieldID: String, value: String) -> String {
        if fieldID == "kind", WorkflowDataKind(rawValue: value) != nil { return "workflow.kind." + value }
        if ["thinking", "preserveThinking", "reasoningEffort"].contains(fieldID) {
            return "chat.configurationValue." + value
        }
        if fieldID == "loadingStrategy" || fieldID == "memoryStrategySelection" {
            if value == "staged" { return "workflow.loading.staged" }
            switch value {
            case "automatic": return "memory.automatic"
            case "fixed": return "memory.fixed"
            case "resident": return "memory.resident"
            case "ssdLayered": return "memory.layered"
            case "streaming": return "memory.streaming"
            default: break
            }
        }
        if fieldID == "mode" {
            switch value {
            case "generate": return "workflow.audioMode.generate"
            case "variation": return "workflow.audioMode.variation"
            case "inpaint": return "workflow.audioMode.inpaint"
            default: break
            }
        }
        switch (fieldID, value) {
        case ("alignment", "left"): return "creative.choice.alignment.left"
        case ("alignment", "center"): return "creative.choice.alignment.center"
        case ("alignment", "right"): return "creative.choice.alignment.right"
        case ("shortMusic", "once"): return "creative.choice.shortMusic.once"
        case ("shortMusic", "loop"): return "creative.choice.shortMusic.loop"
        case ("locale", "en-US"): return "creative.choice.locale.en-US"
        case ("locale", "zh-CN"): return "creative.choice.locale.zh-CN"
        default: break
        }
        if fieldID == "vocal" {
            if value == "instrumental" { return "quick.audio.instrumental" }
            if value == "lyrics" { return "quick.audio.lyricsMode" }
        }
        if value == "auto" { return "workflow.choice.auto" }
        return "workflow.choice.\(fieldID).\(value)"
    }

    @MainActor static func recordedChoiceTitle(
        operationID: String, field: WorkflowFieldDefinition?, value: WorkflowScalar, language: UILanguageStore?
    ) -> String? {
        guard let field, case .choice(let options) = field.kind,
              let raw = value.string, options.contains(raw) else { return nil }
        return choiceTitle(operationID: operationID, fieldID: field.id, value: raw, language: language)
    }

    @MainActor static func choiceTitle(
        operationID: String? = nil, fieldID: String, value: String, language: UILanguageStore?
    ) -> String {
        guard !value.isEmpty else { return value }
        let fallback = workflowText(language, sharedChoiceKey(fieldID: fieldID, value: value), fallback: value)
        guard let operationID else { return fallback }
        return workflowText(language, "workflow.operation.\(operationID).field.\(fieldID).choice.\(value)", fallback: fallback)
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
