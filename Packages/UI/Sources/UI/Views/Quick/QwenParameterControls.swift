import AppKit
import DInference
import Observation
import DWorkbench
import SwiftUI

/// Keep the original editor, including its raw numeric binding, field focus
/// request and model-specific choice restrictions, in the chat settings row.
extension QuickParameterField {
    func chatSettingsRow() -> some View {
        var input = self
        input.hidesTitle = true
        return ChatModelParameterRow(input: input)
    }
}

private struct ChatModelParameterRow: View {
    let input: QuickParameterField
    @Environment(\.dLanguageStore) private var language

    private var numeric: Bool {
        switch input.field.kind {
        case .integer, .decimal: true
        default: false
        }
    }

    var body: some View {
        let title = input.titleOverride ?? WorkflowCanvasPresentation.fieldTitle(
            operationID: input.operationID, field: input.field, language: language)
        ChatSettingRow(title: title, numeric: numeric) {
            let editor = input.toggleStyle(.switch).accessibilityLabel(title)
            if case .choice = input.field.kind, let value = input.value.string {
                editor.help(WorkflowCanvasPresentation.choiceTitle(fieldID: input.field.id, value: value, language: language))
            } else {
                editor
            }
        }
    }
}

/// Both summaries use the fields being edited, including an unfinished numeric input.
struct QwenBudgetDescription: View {
    let node: WorkflowNode
    let field: WorkflowFieldDefinition
    var raw: [String: String] = [:]
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if field.id == "thinkingBudgetTokens" {
            if let help = WorkflowCanvasPresentation.fieldHelp(operationID: node.operationID, field: field, language: language) {
                Text(help).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            let summary = Self.allocation(node: node, raw: raw)
            Text(workflowText(language, summary.key, arguments: summary.arguments))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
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

/// A numeric field editor owns its own typing undo. Transfer editing only when
/// applying a recommendation in that same settings group and window.
@MainActor
@Observable
final class QwenSamplingFocus {
    @ObservationIgnored private let fields = NSMapTable<NSView, NSString>.weakToStrongObjects()
    @ObservationIgnored private weak var button: NSView?
    @ObservationIgnored private var owner: String = ""
    private var editGeneration: UInt64 = 0

    /// AppKit may deliver a final setter for an editor after the replacement
    /// already committed. Only setters built before that replacement expire.
    func guardingNumericEdit<Value>(_ fieldID: String, _ edit: @escaping (Value) -> Void) -> (Value) -> Void {
        guard WorkflowQwenSampling.keys.contains(fieldID) else { return edit }
        let generation = editGeneration
        return { [weak self] value in
            guard self?.editGeneration == generation else { return }
            edit(value)
        }
    }

    /// Leaving a number field may echo its formatted display into the new
    /// binding. Preserve absent raw text unless the user is editing it.
    func ignoresDisplayEcho(fieldID: String, raw: String?, new: String, displayed: String, editing: Bool) -> Bool {
        editGeneration > 0 && WorkflowQwenSampling.keys.contains(fieldID) &&
            raw == nil && !editing && new == displayed
    }

    func replacedSamplingValues() {
        editGeneration &+= 1
    }

    func registerField(_ view: NSView, owner: String = "") {
        fields.setObject(owner as NSString, forKey: view)
    }

    func registerButton(_ view: NSView, owner: String = "") {
        button = view
        self.owner = owner
    }

    @discardableResult
    func perform(_ action: (UndoManager) -> Void) -> Bool {
        guard let window = button?.window, let undo = window.undoManager else { return false }
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            let control = (editor.delegate as? NSView) ?? editor
            let rect = control.visibleRect
            let center = control.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let insideGroup = fields.keyEnumerator().allObjects.contains { item in
                guard let field = item as? NSView, field.window === window,
                      fields.object(forKey: field) as String? == owner,
                      !field.isHiddenOrHasHiddenAncestor else { return false }
                return field.convert(field.visibleRect, to: nil).contains(center)
            }
            if insideGroup {
                guard !editor.hasMarkedText(), window.makeFirstResponder(nil) else { return false }
            }
        }
        action(undo)
        return true
    }
}

#if DEBUG
// The SwiftPM host does not always expose virtual SwiftUI buttons through
// AppKit. Tests use these actual layout bounds for window-local mouse events.
private struct SamplingHitMarker: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = .init(name)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

extension View {
    func samplingHitMarker(_ name: String) -> some View {
        background { SamplingHitMarker(name: name).allowsHitTesting(false).accessibilityHidden(true) }
    }
}
#endif

private struct QwenSamplingMarker: NSViewRepresentable {
    let register: (NSView) -> Void
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { register(view) }
}

private final class QwenButtonLocation {
    weak var view: NSView?
}

extension View {
    func qwenSamplingField(_ field: WorkflowFieldDefinition, operationID: String,
                           owner: String, focus: QwenSamplingFocus) -> some View {
        background {
            if operationID == WorkflowModelRoutes.qwen35 || operationID == WorkflowModelRoutes.qwen38 {
                switch field.kind {
                case .integer, .decimal:
                    QwenSamplingMarker { focus.registerField($0, owner: owner) }
                        .allowsHitTesting(false).accessibilityHidden(true)
                default: EmptyView()
                }
            }
        }
    }
}

struct QwenSamplingControls: View {
    let node: WorkflowNode
    var raw: [String: String] = [:]
    let owner: String
    let focus: QwenSamplingFocus
    let apply: ([String: WorkflowScalar], UndoManager) -> Void
    @State private var location = QwenButtonLocation()
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if let thinking = WorkflowQwenSampling.recommended(operationID: node.operationID, thinking: true),
           let ordinary = WorkflowQwenSampling.recommended(operationID: node.operationID, thinking: false) {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
                controls(thinking, ordinary)
                Text(workflowText(language, "chat.sampling.recommendedHelp")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            .background { QwenSamplingMarker { location.view = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        }
    }

    @ViewBuilder private func controls(_ thinking: [String: WorkflowScalar], _ ordinary: [String: WorkflowScalar]) -> some View {
        WorkbenchActionRow(workflowText(language, "chat.sampling.useRecommended"), icon: "slider.horizontal.3", opens: false) {
            guard let view = location.view else { return }
            focus.registerButton(view, owner: owner)
            focus.perform { undo in
                apply(WorkflowQwenSampling.usesThinking(node.parameters) ? thinking : ordinary, undo)
            }
        }.accessibilityIdentifier("qwen-use-recommended-sampling")
        .help(workflowText(language, "chat.sampling.useRecommended"))
        #if DEBUG
        .samplingHitMarker("qwen-use-recommended-sampling")
        #endif
        Text(workflowText(language, Self.state(node: node, raw: raw, thinking: thinking, ordinary: ordinary)))
            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).accessibilityIdentifier("qwen-sampling-state")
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
