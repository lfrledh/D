import DInference
import DWorkbench
import SwiftUI

/// Both summaries use the fields being edited, including an unfinished numeric input.
struct QwenBudgetDescription: View {
    let node: WorkflowNode
    let field: WorkflowFieldDefinition
    var raw: [String: String] = [:]
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if field.id == "thinkingBudgetTokens" {
            if let help = WorkflowCanvasPresentation.fieldHelp(operationID: node.operationID, field: field, language: language) {
                Text(help).font(.caption).foregroundStyle(.secondary)
            }
            let summary = Self.allocation(node: node, raw: raw)
            Text(workflowText(language, summary.key, arguments: summary.arguments))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("qwen-thinking-allocation")
        }
    }

    static func allocation(node: WorkflowNode, raw: [String: String]) -> (key: String, arguments: [String: String]) {
        guard WorkflowQwenSampling.usesThinking(node.parameters) else { return ("chat.thinkingBudget.thinkingOff", [:]) }
        func value(_ key: String, fallback: Int?) -> Int? {
            if let text = raw[key] { return Int(text) }
            return node.parameters[key]?.integer ?? fallback
        }
        guard let maximum = value("maximumOutputTokens", fallback: nil), maximum > 0,
              let budget = value("thinkingBudgetTokens", fallback: maximum), (0...maximum).contains(budget) else {
            return ("workflow.issue.thinkingBudgetRange", [:])
        }
        if budget == maximum { return ("chat.thinkingBudget.unlimited", [:]) }
        let reasoning = TextRequest.effectiveThinkingBudget(budget, maxTokens: maximum)
        return ("chat.thinkingBudget.summary", ["reasoning": String(reasoning), "answer": String(maximum - reasoning)])
    }
}

struct QwenSamplingControls: View {
    let node: WorkflowNode
    var raw: [String: String] = [:]
    let apply: ([String: WorkflowScalar]) -> Void
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if let thinking = WorkflowQwenSampling.recommended(operationID: node.operationID, thinking: true),
           let ordinary = WorkflowQwenSampling.recommended(operationID: node.operationID, thinking: false) {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                ViewThatFits(in: .horizontal) {
                    HStack { controls(thinking, ordinary) }
                    VStack(alignment: .leading) { controls(thinking, ordinary) }
                }
                Text(workflowText(language, "chat.sampling.recommendedHelp")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func controls(_ thinking: [String: WorkflowScalar], _ ordinary: [String: WorkflowScalar]) -> some View {
        Button(workflowText(language, "chat.sampling.useRecommended")) {
            apply(WorkflowQwenSampling.usesThinking(node.parameters) ? thinking : ordinary)
        }.accessibilityIdentifier("qwen-use-recommended-sampling")
        Text(workflowText(language, Self.state(node: node, raw: raw, thinking: thinking, ordinary: ordinary)))
            .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("qwen-sampling-state")
    }

    static func state(node: WorkflowNode, raw: [String: String], thinking: [String: WorkflowScalar],
                      ordinary: [String: WorkflowScalar]) -> String {
        func matches(_ row: [String: WorkflowScalar]) -> Bool {
            row.allSatisfy { key, expected in
                let fieldValue = node.parameters[key] ?? ["topK": .integer(0), "minP": .decimal(0),
                    "presencePenalty": .decimal(0), "repetitionPenalty": .decimal(1)][key]
                if let text = raw[key] {
                    switch expected {
                    case .integer(let n): return Int(text) == n
                    case .decimal(let n): return Double(text) == n
                    default: return false
                    }
                }
                return fieldValue == expected
            }
        }
        if matches(thinking) { return "chat.sampling.state.thinking" }
        if matches(ordinary) { return "chat.sampling.state.nonThinking" }
        return "chat.sampling.state.custom"
    }
}

/// One native undo action for the six sampling values, scoped to the captured owner.
/// Each direction checks the current fields before writing and preserves unrelated edits.
@MainActor
enum QwenSamplingEdit {
    typealias Values = [String: WorkflowScalar]
    struct Snapshot: Equatable {
        var values: Values
        var raw: [String: String] = [:]
        var invalid: Set<String> = []
    }

    static func apply<Owner: AnyObject, State: Equatable>(to owner: Owner, undo: UndoManager?, name: String,
        before: State, after: State, read: @escaping @MainActor (Owner) -> State?,
        write: @escaping @MainActor (Owner, State) -> Bool) {
        guard read(owner) == before, write(owner, after) else { return }
        if before != after, let undo {
            undo.registerUndo(withTarget: owner) { [weak undo] target in
                Self.apply(to: target, undo: undo, name: name, before: after, after: before, read: read, write: write)
            }
            undo.setActionName(name)
        }
    }
}
