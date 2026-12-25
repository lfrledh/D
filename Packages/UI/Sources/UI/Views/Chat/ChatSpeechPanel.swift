import AppKit
import DWorkbench
import AVFAudio
import SwiftUI

/// System speech is explicit and independent of the selected generation model.
struct ChatSpeechPanel: View {
    let chat: ChatController
    let project: ProjectSession
    let sessionID: UUID
    let onImportAudio: (String) -> Void
    var onOpenSettings: (() -> Void)? = nil
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchContentVisible) private var contentVisible
    @State private var recognitionLanguage: ChatSpeechRecognitionLanguage?
    @State private var capability: ChatSpeechCapability?
    @State private var issue: String? { didSet { issueCode = nil; issueArguments = [:] } }
    @State private var issueCode: String?
    @State private var issueArguments: [String: String] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(workflowText(language, "chat.speechPanel.voiceInput")).font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                Text(workflowText(language, "chat.speechPanel.onDeviceTranscriptionOnlyTheOriginalRecordingIsKeptReview"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                WorkbenchPicker(workflowText(language, "chat.speechPanel.recognitionLanguage"), selection: $recognitionLanguage) {
                    WorkbenchChoice(workflowText(language, "chat.speechPanel.chooseALanguage"), value:nil as ChatSpeechRecognitionLanguage?)
                    WorkbenchChoice(workflowText(language, "chat.speechPanel.mandarinChineseZhCN"), value:Optional(ChatSpeechRecognitionLanguage.mandarin))
                    WorkbenchChoice(workflowText(language, "chat.speechPanel.englishEnUS"), value:Optional(ChatSpeechRecognitionLanguage.english))
                }
                    .disabled(chat.isTranscribing || project.chatRecordingSessionID != nil)
                    .accessibilityIdentifier("chat-recognition-language")
                    .onChange(of: recognitionLanguage) { _, value in
                        capability = value.map { chat.speech.capability(localeIdentifier: $0.rawValue) }
                    }
                if let recognitionLanguage, let capability {
                    Text(workflowText(language, "chat.speechPanel.selectedLanguage", arguments: ["language": recognitionLanguageName(recognitionLanguage)]))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption)
                    Text(workflowText(language, ChatSpeechCapabilityPresentation.statusKey(capability))).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    DisclosureGroup(CommonText.technicalInformation.text(language)) {
                        Text(recognitionLanguage.rawValue)
                        Text(workflowText(language, "chat.speechPanel.permission", arguments: ["status": authorizationText(capability.authorization)]))
                        Text(capability.supportsOnDeviceRecognition
                             ? workflowText(language, "chat.speechPanel.offlineResourcesUnconfirmedUntilTranscriptionOnDeviceRecognitionIsSupported")
                             : workflowText(language, "chat.speechPanel.offlineResourcesUnavailableForThisLanguage"))
                        Text(workflowText(language, capability.recognizerAvailable ? "chat.speechPanel.recognizerCurrentlyAvailable" : "chat.speechPanel.recognizerCurrentlyUnavailable"))
                    }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                } else {
                    Text(workflowText(language, "chat.speechPanel.chooseALanguageBeforeTranscribingOrRecording"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if capability?.authorization == .notDetermined, capability?.localeIdentifier != nil {
                    Button(workflowText(language, "chat.speechPanel.authorizeLocalTranscription")) {
                        Task {
                            _ = await chat.speech.requestRecognitionAuthorization()
                            capability = recognitionLanguage.map {
                                chat.speech.capability(localeIdentifier: $0.rawValue)
                            }
                        }
                    }.help(workflowText(language, "chat.speechPanel.authorizationHelp"))
                }
                VStack(alignment: .leading, spacing: 0) {
                    WorkbenchActionRow(workflowText(language, "chat.speechPanel.chooseAudioAndTranscribe"), icon: "waveform") {
                        if let recognitionLanguage { onImportAudio(recognitionLanguage.rawValue) }
                    }
                        .disabled(project.isBusy || capability?.canTranscribeLocally != true)
                        .accessibilityIdentifier("chat-transcribe-file")
                    WorkbenchDivider()
                    if project.chatRecordingSessionID != nil {
                        Button(workflowText(language, "chat.speechPanel.finishRecording")) { Task { await project.finishChatRecording() } }
                            .buttonStyle(WorkbenchPrimaryButtonStyle())
                    } else {
                        WorkbenchActionRow(workflowText(language, "chat.speechPanel.recordVoice"), icon: "mic", opens: false) {
                            if let recognitionLanguage {
                                Task { await project.startChatRecording(sessionID: sessionID, controller: chat,
                                                                        locale: recognitionLanguage.rawValue,
                                                                        recordingName: workflowText(language, "chat.speechPanel.recordingName"),
                                                                        transcriptName: workflowText(language, "chat.speechPanel.transcriptName"),
                                                                        draftName: workflowText(language, "chat.speechPanel.transcriptDraftName")) }
                            }
                        }.disabled(project.isBusy || capability?.canTranscribeLocally != true)
                    }
                    if chat.isTranscribing {
                        WorkbenchDivider()
                        WorkbenchActionRow(workflowText(language, "chat.speechPanel.stopTranscription"), icon: "stop", opens: false) { Task { await chat.cancelSpeechTranscription() } }
                        Text(chatRecognitionText(chat.speechRecognitionState, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    }
                }
                if let draft = chat.speechDrafts[sessionID] {
                    Text(workflowText(language, "chat.speechPanel.transcribedText")).font(.headline)
                    Text(draft.textSnapshot ?? "").textSelection(.enabled)
                    VStack(alignment: .leading, spacing: 0) {
                        WorkbenchActionRow(workflowText(language, "chat.speechPanel.appendToDraft"), icon: "text.badge.plus", opens: false) { change { try chat.adoptSpeechDraft(sessionID: sessionID) } }.help(workflowText(language, "chat.speechPanel.appendHelp"))
                        WorkbenchDivider()
                        WorkbenchActionRow(workflowText(language, "chat.speechPanel.dismissTranscript"), icon: "xmark", opens: false) { change { try chat.discardSpeechDraft(sessionID: sessionID) } }.help(workflowText(language, "chat.speechPanel.dismissHelp"))
                    }
                }
                WorkbenchDivider()
                WorkbenchActionRow(workflowText(language, "chat.speechPanel.voiceAndSpeedSettings"), icon: "gearshape") { onOpenSettings?() }
                    .disabled(onOpenSettings == nil)
                VStack(alignment: .leading, spacing: 0) {
                    WorkbenchActionRow(workflowText(language, "chat.speechPanel.readDraft"), icon: "speaker.wave.2", opens: false) {
                        change { try chat.speech.speak(chat.state.sessions.first { $0.id == sessionID }?.draft ?? "") }
                    }.disabled(chat.speechPlaybackState != .idle)
                    if chat.speechPlaybackState != .idle { WorkbenchDivider() }
                    if chat.speechPlaybackState == .speaking { WorkbenchActionRow(workflowText(language, "chat.speechPanel.pauseReading"), icon: "pause", opens: false) { chat.speech.pauseSpeech() } }
                    if chat.speechPlaybackState == .paused { WorkbenchActionRow(workflowText(language, "chat.speechPanel.resume"), icon: "play", opens: false) { chat.speech.resumeSpeech() } }
                    if chat.speechPlaybackState != .idle {
                        WorkbenchDivider()
                        WorkbenchActionRow(workflowText(language, "chat.speechPanel.stopReading"), icon: "stop", opens: false) { chat.speech.stopSpeech() }
                    }
                }
                if let issue { Text(ChatErrorText.display(issue, code: issueCode, arguments: issueArguments, language: language)).foregroundStyle(.red).textSelection(.enabled) }
                if let message = project.errorMessage { WorkbenchIssueText(raw: message, key: project.errorCode, arguments: project.errorArguments ?? [:]).foregroundStyle(.red).workbenchSheetFont(WorkbenchDesign.Font.caption) }
            }
        }.onChange(of: contentVisible, initial: true) { _, visible in
            if visible { refreshCapability() }
        }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshCapability() }
    }
    private func refreshCapability() {
        capability = recognitionLanguage.map { chat.speech.capability(localeIdentifier: $0.rawValue) }
    }
    private func recognitionLanguageName(_ value: ChatSpeechRecognitionLanguage) -> String {
        Locale(identifier: language?.effectiveLanguageIdentifier ?? "en").localizedString(forIdentifier: value.rawValue) ?? value.rawValue
    }
    private func authorizationText(_ authorization: ChatSpeechAuthorization) -> String {
        switch authorization {
        case .notDetermined: workflowText(language, "chat.speechPanel.notRequested")
        case .denied: workflowText(language, "chat.speechPanel.denied")
        case .restricted: workflowText(language, "chat.speechPanel.restricted")
        case .authorized: workflowText(language, "chat.speechPanel.allowed")
        }
    }
    private func change(_ action: () throws -> Void) {
        do { try action(); issue = nil } catch { issue = error.localizedDescription; issueCode = ChatToolIssue.code(error); issueArguments = ChatToolIssue.arguments(error) ?? [:] }
    }
}

/// Uses the same complete admission contract as the transcription service.
enum ChatSpeechCapabilityPresentation {
    static func statusKey(_ value: ChatSpeechCapability) -> String {
        if value.canTranscribeLocally { return "chat.speechPanel.readyToTranscribe" }
        switch value.authorization {
        case .notDetermined: return "chat.speechPanel.notRequested"
        case .denied: return "chat.speechPanel.denied"
        case .restricted: return "chat.speechPanel.restricted"
        case .authorized: break
        }
        if value.admissionError == .localeUnsupported || value.admissionError == .onDeviceUnavailable { return "chat.speechPanel.offlineResourcesUnavailableForThisLanguage" }
        return "chat.speechPanel.recognizerCurrentlyUnavailable"
    }
}
