import SwiftUI
import DWorkbench

/// Typed metadata failures retain language-independent identity until presentation.
@MainActor func sharedLibraryErrorText(_ error: any Error, language: UILanguageStore?) -> String {
    let issue = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
    return workflowText(language, issue.code ?? "workflow.stepStatus.failed", arguments: issue.arguments ?? [:])
}

@MainActor func chatConnectionText(_ status: ChatMCPStatus, language: UILanguageStore?) -> String {
    switch status {
    case .disconnected: workflowText(language, "chat.connection.disconnected")
    case .connecting: workflowText(language, "chat.connection.connecting")
    case .connected(let endpoint): workflowText(language, "chat.connection.connected", arguments: ["endpoint": endpoint])
    case .stopping: workflowText(language, "chat.connection.stopping")
    case .localStoppedServerUnknown: workflowText(language, "chat.connection.localStoppedServerUnknown")
    }
}
@MainActor func chatRecognitionText(_ status: ChatSpeechRecognitionState, language: UILanguageStore?) -> String {
    switch status {
    case .idle: return workflowText(language, "chat.recognition.idle")
    case .recognizing: return workflowText(language, "chat.recognition.recognizing")
    case .stopping(let reason), .stalledDrain(let reason):
        let key: String
        if case .stopping = status { key = "stopping" } else { key = "stalledDrain" }
        let cause: String
        switch reason { case .cancelled: cause = "cancelled"; case .timedOut: cause = "timedOut" }
        return workflowText(language, "chat.recognition." + key, arguments: ["reason": workflowText(language, "chat.recognition." + cause)])
    }
}
