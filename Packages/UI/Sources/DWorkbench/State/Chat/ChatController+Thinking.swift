import Foundation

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
