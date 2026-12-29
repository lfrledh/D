import Foundation

extension ChatController {
    /// Only a successful explicit edit changes later conversations. Presets,
    /// replay and model selection also call updateConfiguration, but do not set this preference.
    public func editParameter(_ key: String, configuration: WorkflowNode, sessionID: UUID) throws {
        try updateConfiguration(configuration, sessionID: sessionID)
        guard key == "thinking" else { return }
        switch configuration.parameters[key] {
        case .flag(let enabled): thinkingPreference.current = enabled ? .on : .off
        case .text(let raw):
            if let value = ChatThinkingChoice(rawValue: raw) { thinkingPreference.current = value }
        default: break
        }
    }

    public func selectModelConfiguration(_ node: WorkflowNode, sessionID: UUID) throws {
        var selection = node
        if let session = state.sessions.first(where: { $0.id == sessionID }),
           session.configuration == nil, session.messages.isEmpty, session.attempts.isEmpty,
           let choice = session.firstThinkingChoice,
           WorkflowModelRoutes.exposesThinking(node.parameters["modelID"]?.string),
           let field = WorkflowRegistry.standard.definition(for: node)?.fields.first(where: { $0.id == "thinking" }) {
            selection.applyThinking(choice, field: field)
        }
        try updateConfiguration(selection, sessionID: sessionID)
        let prefix = sessionID.uuidString + ":"
        parameterText = parameterText.filter { !$0.key.hasPrefix(prefix) }
        invalidParameterFields = invalidParameterFields.filter { !$0.hasPrefix(prefix) }
    }
}
