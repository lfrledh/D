import DWorkbench
import SwiftUI

struct AudioBoundaryEditor: View {
    let title: String
    @Binding var frames: Int
    let sampleRate: Int

    var body: some View {
        let actual = Double(frames) / Double(sampleRate)
        let seconds = Binding<Double>(get: { actual }, set: { value in
            if let frame = DeclaredFieldRules.frames(seconds: value, rate: sampleRate) { frames = frame }
        })
        VStack(alignment: .leading) {
            TextField(title, value: seconds, format: .number.precision(.fractionLength(0...8)))
            Text(actual, format: .number.precision(.fractionLength(0...8)))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

extension WorkflowCanvasPresentation {
    @MainActor static func choiceTitle(fieldID: String, value: String, language: UILanguageStore?) -> String {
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