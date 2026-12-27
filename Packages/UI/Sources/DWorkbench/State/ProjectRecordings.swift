import Foundation
import Observation

/// Owns the capture identity from admission through publication. No stored
/// references back to the session. Navigation drains without transcribing.
@MainActor @Observable
final class ProjectRecordings {
    private(set) var workflowRecordingNodeID: UUID?
    private(set) var chatRecordingSessionID: UUID?
    @ObservationIgnored private var chatCapture: (id: UUID, chat: ChatController, store: ProjectStore, audio: ProjectAudioController, identity: AudioCaptureHandle?, locale: String, transcriptName: String, draftName: String)?
    @ObservationIgnored private var workflowCapture: (id: UUID, controller: WorkflowController, target: WorkflowAssetBindingTarget, audio: ProjectAudioController, admitted: Bool, identity: AudioCaptureHandle?)?

    var hasChatCapture: Bool { chatCapture != nil }
    var hasWorkflowCapture: Bool { workflowCapture != nil }
    var isIdle: Bool { !hasChatCapture && !hasWorkflowCapture }

    func startChat(sessionID: UUID, controller: ChatController, store: ProjectStore, audio: ProjectAudioController,
                   locale: String, recordingName: String, transcriptName: String, draftName: String,
                   prepare: () async throws -> Void, current: () -> Bool, failed: (Error) -> Void) async {
        let id = UUID()
        chatCapture = (id, controller, store, audio, nil, locale, transcriptName, draftName); chatRecordingSessionID = sessionID
        do {
            try await prepare()
            guard current(), chatCapture?.id == id else { return }
            let identity = await audio.startRecordingWithIdentity(name: recordingName)
            guard chatCapture?.id == id else { return }
            guard let identity else { throw DIssue(audio.errorMessage ?? "录音未开始。", code: audio.errorCode ?? "project.failure.recordingNotStarted", arguments: audio.errorArguments) }
            chatCapture?.identity = identity
        } catch {
            if chatCapture?.id == id { chatCapture = nil; chatRecordingSessionID = nil }
            failed(error)
        }
    }

    func finishChat(current: (ChatController, ProjectStore) -> Bool, failed: (Error, Bool) -> Void) async {
        guard let capture = chatCapture, let owner = chatRecordingSessionID else { return }
        var recordingSaved = false
        do {
            guard let identity = capture.identity else {
                _ = await capture.audio.finishRecording()
                if chatCapture?.id == capture.id { chatCapture = nil; chatRecordingSessionID = nil }
                return
            }
            let assetID = try await capture.audio.finishRecordingAsset(identity)
            recordingSaved = true
            guard chatCapture?.id == capture.id else { return }
            chatCapture = nil; chatRecordingSessionID = nil
            guard current(capture.chat, capture.store) else { return }
            let reference = try await capture.store.pinWorkflowAsset(assetID)
            try await capture.chat.transcribeSpeech(reference, sessionID: owner, locale: capture.locale, transcriptName: capture.transcriptName, draftName: capture.draftName)
        } catch {
            failed(error, recordingSaved)
        }
    }

    func startWorkflow(nodeID: UUID, controller: WorkflowController, target: WorkflowAssetBindingTarget,
                       audio: ProjectAudioController, name: () -> String, prepare: () async throws -> Void,
                       current: () -> Bool) async {
        let id = UUID()
        workflowCapture = (id, controller, target, audio, false, nil); workflowRecordingNodeID = nodeID
        do {
            try await prepare()
            guard current(), controller.isCurrent(target), workflowCapture?.id == id, !audio.isBusy else {
                throw AudioMediaError.unavailable("录音开始前项目或输入已改变", presentationCode: "media.audio.unavailable.recordingInputChanged")
            }
            workflowCapture?.admitted = true
            let identity = await audio.startRecordingWithIdentity(name: name())
            guard workflowCapture?.id == id else { return }
            guard let identity else { throw AudioMediaError.unavailable(audio.errorMessage ?? "未开始录音", presentationCode: audio.errorCode ?? "media.audio.recordingNotStarted", arguments: audio.errorArguments) }
            workflowCapture?.identity = identity
        } catch {
            if workflowCapture?.id == id { workflowCapture = nil; workflowRecordingNodeID = nil }
            controller.reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed"))
        }
    }

    func finishWorkflow(current: (WorkflowController) -> Bool) async {
        guard let capture = workflowCapture else { return }
        do {
            if let identity = capture.identity {
                let assetID = try await capture.audio.finishRecordingAsset(identity)
                guard workflowCapture?.id == capture.id else { return }
                workflowCapture = nil; workflowRecordingNodeID = nil
                guard current(capture.controller) else { return }
                await capture.controller.bindRecordedAsset(assetID, target: capture.target)
            } else {
                // Explicitly cancel a permission wait, without adopting an old recording.
                if capture.admitted { _ = await capture.audio.finishRecording() }
                if workflowCapture?.id == capture.id { workflowCapture = nil; workflowRecordingNodeID = nil }
            }
        } catch { capture.controller.reportIssue(DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }

    func releaseForRecovery(audio: ProjectAudioController, id: UUID) {
        if let capture = workflowCapture, capture.audio === audio,
           capture.identity?.contextID == audio.contextID, capture.identity?.captureID == id {
            workflowCapture = nil; workflowRecordingNodeID = nil
        }
    }

    func prepareForNavigation(audio: ProjectAudioController?, discardInputs: Bool) async -> Bool {
        let capturedID = chatCapture?.id
        guard await audio?.prepareForNavigation(discardInputs: discardInputs) != false else { return false }
        if let capturedID, chatCapture?.id == capturedID {
            chatCapture = nil; chatRecordingSessionID = nil
        }
        return true
    }

    func detachAfterDrain() {
        workflowCapture = nil
        workflowRecordingNodeID = nil
        chatCapture = nil
        chatRecordingSessionID = nil
    }
}
