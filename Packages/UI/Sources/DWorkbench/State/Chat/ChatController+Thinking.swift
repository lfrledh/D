import Foundation

public enum ChatGenerationPhase: String, Sendable {
    case preparing, generating, stopping, saving, completed, length, stopped, failed
    case awaitingLowMemoryDecision, lowMemoryExecution, reasoning, lowMemoryReasoning

    func showingReasoning(_ active: Bool) -> Self {
        guard active else { return self }
        switch self {
        case .preparing, .generating: return .reasoning
        case .lowMemoryExecution: return .lowMemoryReasoning
        default: return self
        }
    }
    public static func updated(by code: String, previous: Self, cancelling: Bool) -> Self {
        if cancelling && code != "savingResult" { return .stopping }
        switch code {
        case "savingResult": return .saving
        case "phase.cancelling": return .stopping
        case "phase.awaitingLowMemoryDecision": return .awaitingLowMemoryDecision
        case "phase.lowMemoryExecution": return .lowMemoryExecution
        case "phase.running", "phase.generatingRaw": return previous == .lowMemoryExecution ? previous : .generating
        case "preparingContext", "phase.preparing", "phase.verifyingModel",
             "phase.tokenizing", "phase.loadingModel", "phase.preparingContext": return previous == .lowMemoryExecution ? previous : .preparing
        default: return previous // Ordinary successful release is not a user stop.
        }
    }
}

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
