import DInference
import DWorkbench
import SwiftUI

/// Shared presentation gate for every control that can start model work.
/// ChatController still performs the final admission check.
enum ChatRunAdmission {
    static func allowsReplay(_ session: ChatSession, attempt: ChatAttempt, isRunning: Bool,
                             hasPendingSave: Bool, hasSaveIssue: Bool) -> Bool {
        guard let seed = attempt.node.parameters["seed"]?.string, UInt64(seed) != nil else { return false }
        return !session.archived && session.contextChoices?.deletedAt == nil && !isRunning && !hasPendingSave && !hasSaveIssue &&
            attempt.sessionID == session.id && attempt.status != .running && attempt.status != .saving
    }

    static func allows(_ session: ChatSession, isRunning: Bool, hasPendingSave: Bool,
                       hasSaveIssue: Bool, invalidFields: Set<String>) -> Bool {
        !session.archived && session.contextChoices?.deletedAt == nil && session.configuration != nil && !isRunning &&
        !hasPendingSave && !hasSaveIssue &&
        !invalidFields.contains(where: { $0.hasPrefix(session.id.uuidString + ":") })
    }

    static func allowsSend(_ session: ChatSession, isRunning: Bool, hasPendingSave: Bool,
                           hasSaveIssue: Bool, invalidFields: Set<String>) -> Bool {
        allows(session, isRunning: isRunning, hasPendingSave: hasPendingSave,
               hasSaveIssue: hasSaveIssue, invalidFields: invalidFields) &&
        !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor enum ChatNewConversation {
    /// The usual only-model selection waits until generation ends. Until then,
    /// carry the generating conversation's model, never its other settings.
    @discardableResult
    static func create(in chat: ChatController, title: String, language: UILanguageStore?) throws -> UUID {
        let source = chat.canStopGeneration ? chat.activeSessionID ?? chat.preparingSendSessionID : nil
        let node = chat.state.sessions.first { $0.id == source }?.configuration
        let id = try chat.newSession(title: title)
        if let node, let identity = node.parameters["modelID"]?.string, !identity.isEmpty,
           let carried = configuration(operation: node.operationID, identity: identity, language: language) {
            try chat.selectModelConfiguration(carried, sessionID: id)
        }
        return id
    }

    static func configuration(operation: String, identity: String, language: UILanguageStore?) -> WorkflowNode? {
        guard let definition = WorkflowRegistry.standard.operation(operation)?.definition else { return nil }
        var node = definition.makeNode { key, fallback in workflowText(language, key, fallback: fallback) }
        node.title = WorkflowCanvasPresentation.operationTitle(definition, language: language)
        node.parameters["modelID"] = .text(identity); node.parameters["outputMode"] = .text("text")
        return node
    }
}
