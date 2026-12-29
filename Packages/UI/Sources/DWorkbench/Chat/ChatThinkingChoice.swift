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
