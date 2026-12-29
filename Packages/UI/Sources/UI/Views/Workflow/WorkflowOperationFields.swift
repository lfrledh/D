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
struct WorkflowFieldEditor: View {
    let field: WorkflowFieldDefinition
    let operationID: String
    let nodeID: UUID
    @Binding var pendingTextFocus: UUID?
    @FocusState private var editingText: Bool
    @State private var request: UUID?
    let timingText: Binding<String?>?
    let modelIdentity: String?
    let value: WorkflowScalar
    let readOnly: Bool
    let modelName: String?
    let onChange: (WorkflowScalar) -> Void
    @Environment(\.dLanguageStore) private var languageStore

    private var title: String {
        WorkflowCanvasPresentation.fieldTitle(operationID: operationID, field: field, language: languageStore)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.medium))
            if let modelName {
                HStack {
                    Text(modelName)
                        .font(.system(size: 13, weight: .medium))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                editor
            }
        }
        .help(WorkflowCanvasPresentation.fieldHelp(operationID: operationID, field: field, language: languageStore) ?? "")
        .accessibilityIdentifier("workflow-field-\(field.id)")
    }

    @ViewBuilder
    private var editor: some View {
        switch field.kind {
        case .text(let multiline):
            if DeclaredFieldRules.editsMelody(field.id, operation: operationID) {
                WorkflowMelodyEditor(source: textBinding, language: languageStore).disabled(readOnly)
            } else if multiline {
                WorkbenchMultilineField(text: textBinding, identifier: "workflow-field-\(field.id)", label: title, focusRequest: request)
                    .onChange(of: pendingTextFocus, initial: true) { _, id in
                        guard id == nodeID, field.id == "text", !readOnly else { return }
                        request = UUID()
                        pendingTextFocus = nil
                    }
                    .frame(minHeight: 72)
                    .workbenchInputSurface()
                    .disabled(readOnly)
            } else {
                TextField(title, text: textBinding).disabled(readOnly)
            }
        case .integer:
            if let rate = DeclaredFieldRules.sampleRate(field.id, operation: operationID) {
                AudioBoundaryEditor(title: title, frames: integerBinding, sampleRate: rate).disabled(readOnly)
            } else if let timingText {
                // A formatted integer binding alone cannot report cleared or unfinished input.
                TextField(title, text: Binding(
                    get: { timingText.wrappedValue ?? value.integer.map { String($0) } ?? "" },
                    set: { text in
                        timingText.wrappedValue = text
                        if let number = Int(text) { onChange(.integer(number)) }
                    }
                ))
                .disabled(readOnly)
                .focused($editingText)
                .onSubmit { timingText.wrappedValue = nil }
                .onChange(of: editingText) { _, focused in
                    if !focused { timingText.wrappedValue = nil }
                }
                .onChange(of: value) { _, updated in
                    if let text = timingText.wrappedValue, Int(text) != updated.integer {
                        timingText.wrappedValue = nil
                    }
                }
                .id(nodeID)
            } else {
                TextField(title, value: integerBinding, format: .number).disabled(readOnly)
            }
        case .decimal:
            TextField(title, value: decimalBinding, format: .number).disabled(readOnly)
        case .flag:
            Toggle(title, isOn: flagBinding).labelsHidden().disabled(readOnly)
        case .choice(let choices):
            WorkbenchPicker(title, selection: textBinding) {
                WorkbenchChoiceForEach(choices, id: \.self) { option in
                    WorkbenchChoice(WorkflowCanvasPresentation.choiceTitle(fieldID: field.id, value: option, language: languageStore), value: option)
                        .disabled(field.id == "loadingStrategy" && WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: option))
                }
            }
            .labelsHidden()
            .disabled(readOnly)
            if ["loadingStrategy", "memoryStrategySelection"].contains(field.id) {
                Text(workflowText(languageStore, value.string == "automatic" ? "memory.automaticHelp" : "memory.fixedHelp"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            if field.id == "loadingStrategy", WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: "ssdLayered") {
                Text(workflowText(languageStore, "workflow.loading.quantizedRestriction"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(value.string == "ssdLayered" ? .orange : .secondary)
            }
        }
    }

    private var textBinding: Binding<String> {
        Binding(get: { value.string ?? "" }, set: { onChange(.text($0)) })
    }
    private var integerBinding: Binding<Int> {
        Binding(get: { value.integer ?? 0 }, set: { onChange(.integer($0)) })
    }
    private var decimalBinding: Binding<Double> {
        Binding(get: { value.decimal ?? 0 }, set: { onChange(.decimal($0)) })
    }
    private var flagBinding: Binding<Bool> {
        Binding(get: { value.flag ?? false }, set: { onChange(.flag($0)) })
    }
}
