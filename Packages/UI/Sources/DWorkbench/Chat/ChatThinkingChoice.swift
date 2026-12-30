import Foundation

enum ChatThinkingChoice: String, Codable, Sendable {
    case model, on, off

    init?(_ value: WorkflowScalar?) {
        if let flag = value?.flag { self = flag ? .on : .off }
        else if let raw = value?.string, let choice = Self(rawValue: raw) { self = choice }
        else { return nil }
    }

    func apply(to node: inout WorkflowNode, field: WorkflowFieldDefinition) {
        if field.kind == .flag {
            node.parameters[field.id] = self == .model ? field.defaultValue : .flag(self == .on)
        } else {
            node.parameters[field.id] = .text(rawValue)
        }
        if self == .off, node.parameters["reasoningEffort"]?.string != nil {
            node.parameters["reasoningEffort"] = .text("model")
        }
    }
}

@MainActor final class ChatThinkingPreference {
    private static let key = "D.Chat.FirstThinkingChoice.v1"
    private let settings: UserDefaults?
    private var local: ChatThinkingChoice
    init(settings: UserDefaults?, persist: Bool) {
        self.settings = persist ? settings : nil
        local = settings?.string(forKey: Self.key).flatMap(ChatThinkingChoice.init(rawValue:)) ?? .off
    }

    var current: ChatThinkingChoice {
        get { settings?.string(forKey: Self.key).flatMap(ChatThinkingChoice.init(rawValue:)) ?? local }
        set {
            local = newValue
            settings?.set(newValue.rawValue, forKey: Self.key)
        }
    }
}

extension WorkflowNode {
    public var outputBudgetKey: String {
        if parameters["maximumOutputTokens"] == nil, parameters["maximumOutput"] != nil { return "maximumOutput" }
        return "maximumOutputTokens"
    }

    public var languageOutputLimit: Int? { parameters[outputBudgetKey]?.integer }

    mutating func setLanguageOutputLimit(_ value: Int) {
        let key = outputBudgetKey
        parameters[key] = .integer(value)
    }

    public var thinkingDisabled: Bool {
        parameters["thinking"] == .text("off") || parameters["thinking"] == .flag(false)
    }

}

extension ChatAttempt {
    public var stoppedBeforeAnswer: Bool {
        guard let stoppedBody, stoppedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              WorkflowTextSampling.usesThinking(node.parameters),
              let reasoning = response?.reasoningText else { return false }
        return !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var directAnswerConfiguration: WorkflowNode? {
        guard stoppedBeforeAnswer,
              WorkflowModelRoutes.exposesThinking(node.parameters["modelID"]?.string),
              let field = WorkflowRegistry.standard.definition(for: node)?.fields.first(where: { $0.id == "thinking" })
        else { return nil }
        var copy = node
        ChatThinkingChoice.off.apply(to: &copy, field: field)
        return copy
    }
}
