import Foundation
import Testing
@testable import DWorkbench

@MainActor struct ChatThinkingChoiceTests {
    @Test func stoppedRetryUsesAFrozenCopyWithThinkingOff() throws {
        let profile = try #require(try TextModelProfiles.registeredVLM().first)
        var node = try #require(WorkflowRegistry.standard.operation(profile.operationID)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:" + profile.revision)
        node.parameters["thinking"] = .text("on")
        var attempt = ChatAttempt(sessionID: UUID(), userMessageID: UUID(), assistantMessageID: UUID(),
                                  node: node, messagesJSON: "[]", inputs: [:], systemPrompt: "original", status: .partial)
        attempt.response = .init(rawText: "draft", reasoningText: "draft", finalText: nil, finishReason: .incomplete)
        #expect(attempt.directAnswerConfiguration == nil)
        attempt.languageEnd = .init(.stopped)
        let copy = try #require(attempt.directAnswerConfiguration)
        #expect(attempt.node == node)
        node.parameters["thinking"] = .text("off")
        #expect(copy == node)
        attempt.response = .init(rawText: "draft!", reasoningText: "draft", finalText: "!", finishReason: .incomplete)
        #expect(attempt.directAnswerConfiguration == nil)
    }

    @Test func onlyExplicitEditsAffectNewSessionsIncludingFirstBindingAfterReopen() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Chat.dproject"), name: "Chat")
        let suite = "chat-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = ChatSession()
        var state = ChatState()
        state.sessions = [old]
        state.selectedSessionID = old.id
        try await store.saveChatState(state, expectedRevision: 0)
        let chat = ChatController(store: store, settings: defaults) { throw DIssue("No requests") }
        await chat.load()
        let profile = try #require(try TextModelProfiles.registeredVLM().first)
        var base = try #require(WorkflowRegistry.standard.operation(profile.operationID)?.definition.makeNode())
        base.parameters["modelID"] = .text("text:" + profile.revision)
        base.parameters["thinking"] = .text("model")
        try chat.selectModelConfiguration(base, sessionID: old.id)
        #expect(chat.selectedSession?.configuration?.parameters["thinking"] == .text("model"))
        let first = try chat.newSession()
        try chat.selectModelConfiguration(base, sessionID: first)
        #expect(chat.selectedSession?.configuration?.parameters["thinking"] == .text("off"))
        var on = base
        on.parameters["thinking"] = .text("on")
        try chat.editParameter("thinking", configuration: on, sessionID: first)
        try chat.updateConfiguration(base, sessionID: first)
        let second = try chat.newSession()
        try await chat.flush()
        let reopened = ChatController(store: store, settings: defaults) { throw DIssue("No requests") }
        await reopened.load()
        try reopened.selectModelConfiguration(base, sessionID: second)
        #expect(reopened.selectedSession?.configuration?.parameters["thinking"] == .text("on"))
        try reopened.editParameter("thinking", configuration: base, sessionID: second)
        let third = try reopened.newSession()
        try reopened.selectModelConfiguration(on, sessionID: third)
        #expect(reopened.selectedSession?.configuration?.parameters["thinking"] == .text("model"))
        #expect(reopened.state.sessions.first { $0.id == first }?.configuration?.parameters["thinking"] == .text("model"))
        try await reopened.flush()
        try await store.close()
    }
}
