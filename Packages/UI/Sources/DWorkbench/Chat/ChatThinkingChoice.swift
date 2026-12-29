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

extension ChatController {
    /// Only a successful explicit edit changes later conversations. Presets,
    /// replay and model selection also call updateConfiguration, but do not set this preference.
    public func editParameter(_ key: String, configuration: WorkflowNode, sessionID: UUID) throws {
        try updateConfiguration(configuration, sessionID: sessionID)
        if key == "thinking", let raw = configuration.parameters[key]?.string,
           let value = ChatThinkingChoice(rawValue: raw) {
            thinkingPreference.current = value
        }
    }

    public func selectModelConfiguration(_ node: WorkflowNode, sessionID: UUID) throws {
        var selection = node
        if let session = state.sessions.first(where: { $0.id == sessionID }),
           session.configuration == nil, session.messages.isEmpty, session.attempts.isEmpty,
           let choice = session.firstThinkingChoice,
           WorkflowModelRoutes.exposesThinking(node.parameters["modelID"]?.string),
           WorkflowRegistry.standard.definition(for: node)?.fields.contains(where: { $0.id == "thinking" }) == true {
            selection.parameters["thinking"] = .text(choice.rawValue)
            if choice == .off, selection.parameters["reasoningEffort"] != nil {
                selection.parameters["reasoningEffort"] = .text("model")
            }
        }
        try updateConfiguration(selection, sessionID: sessionID)
        let prefix = sessionID.uuidString + ":"
        parameterText = parameterText.filter { !$0.key.hasPrefix(prefix) }
        invalidParameterFields = invalidParameterFields.filter { !$0.hasPrefix(prefix) }
    }
}

extension ChatAttempt {
    public var stoppedBeforeAnswer: Bool {
        guard let stoppedBody, stoppedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              node.parameters["thinking"]?.string != "off",
              let reasoning = response?.reasoningText else { return false }
        return !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var directAnswerConfiguration: WorkflowNode? {
        guard stoppedBeforeAnswer,
              WorkflowModelRoutes.exposesThinking(node.parameters["modelID"]?.string),
              WorkflowRegistry.standard.definition(for: node)?.fields.contains(where: { $0.id == "thinking" }) == true
        else { return nil }
        var copy = node
        copy.parameters["thinking"] = .text("off")
        if copy.parameters["reasoningEffort"] != nil { copy.parameters["reasoningEffort"] = .text("model") }
        return copy
    }
}
