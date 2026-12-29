import Foundation

enum ChatThinkingChoice: String, Codable, Sendable { case model, on, off }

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

    mutating func applyThinking(_ choice: ChatThinkingChoice, field: WorkflowFieldDefinition) {
        switch field.kind {
        case .flag:
            parameters[field.id] = choice == .model ? field.defaultValue : .flag(choice == .on)
        default:
            parameters[field.id] = .text(choice.rawValue)
        }
        if choice == .off, parameters["reasoningEffort"] != nil {
            parameters["reasoningEffort"] = .text("model")
        }
    }
}

extension ChatAttempt {
    public var stoppedBeforeAnswer: Bool {
        guard let stoppedBody, stoppedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !node.thinkingDisabled,
              let reasoning = response?.reasoningText else { return false }
        return !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var directAnswerConfiguration: WorkflowNode? {
        guard stoppedBeforeAnswer,
              WorkflowModelRoutes.exposesThinking(node.parameters["modelID"]?.string),
              let field = WorkflowRegistry.standard.definition(for: node)?.fields.first(where: { $0.id == "thinking" })
        else { return nil }
        var copy = node
        copy.applyThinking(.off, field: field)
        return copy
    }
}
