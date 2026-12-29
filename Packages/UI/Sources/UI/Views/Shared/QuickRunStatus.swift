import AppKit
import AVKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

enum QuickRunStatus {
    @MainActor private static func otherCategory(_ category: QuickCategory, detail: WorkflowProgressMessage?,
                                                 language: UILanguageStore?) -> String {
        let steps = detail?.steps != nil
        let key = switch category {
        case .video: steps ? "workflow.progress.quick.videoSteps" : "workflow.progress.quick.video"
        case .image: steps ? "workflow.progress.quick.imageSteps" : "workflow.progress.quick.image"
        case .audio: steps ? "workflow.progress.quick.audioSteps" : "workflow.progress.quick.audio"
        case .text: "workflow.progress.quick.text"
        }
        return workflowText(language, key, arguments: detail?.arguments ?? [:])
    }

    @MainActor static func chatText(_ chat: ChatController, language: UILanguageStore?) -> String {
        switch chat.displayPhase {
        case .stopping, .saving, .awaitingLowMemoryDecision, .completed, .length, .stopped, .failed:
            return workflowText(language, "chat.phase." + chat.displayPhase.rawValue)
        default:
            if let activity = chat.executionSnapshot, ["queued", "waitingForRelease", "releasing", "cancelling"].contains(activity.stage) {
                return workspaceText(language, "phase." + activity.stage)
            }
            return otherCategory(.text, detail: nil, language: language)
        }
    }

    @MainActor static func text(_ quick: QuickGenerationController, language: UILanguageStore?) -> String {
        guard quick.activeRunID != nil else { return workflowProgressText(.init("savingResult"), language: language) }
        return text(active: quick.activeCategory, visible: quick.category, activity: quick.executionSnapshot,
                    message: quick.progressPresentation, raw: quick.phase, cancelling: quick.isCancelling, language: language)
    }

    @MainActor static func text(active: QuickCategory?, visible: QuickCategory, activity: WorkflowCallActivity?,
                                message: WorkflowProgressMessage?, raw: String, cancelling: Bool,
                                language: UILanguageStore?) -> String {
        if let message, ["savingResult", "quick.ended", "phase.releasing", "phase.saving"].contains(message.code) {
            return workflowProgressText(message, language: language)
        }
        if activity?.stage == "releasing" { return workspaceText(language, "phase.releasing") }
        if cancelling { return workflowProgressText(.init("quick.cancelling"), language: language) }
        if let message, ["quick.savingInputs", "quick.cancelling", "phase.cancelling"].contains(message.code) {
            return workflowProgressText(message, language: language)
        }
        if let activity, ["queued", "waitingForRelease", "awaitingLowMemoryDecision", "cancelling", "saving"].contains(activity.stage) {
            return workspaceText(language, "phase." + activity.stage)
        }
        // The activity has the outer Quick batch numbering. Only completed/total
        // from a step event may follow the name on a different category's page.
        let detail = activity?.message ?? message
        if let active, active != visible {
            return otherCategory(active, detail: detail, language: language)
        }
        if let detail, detail.steps != nil || detail.isVideoPhase {
            return workflowProgressText(detail, language: language)
        }
        if let status = executionStageText(activity, language: language) { return status }
        if let detail, detail.code == "generatingCandidate" { return workflowProgressText(detail, language: language) }
        if activity?.phase == "lowMemoryExecution" { return workspaceText(language, "phase.lowMemoryExecution") }
        return message.map { workflowProgressText($0, language: language) } ?? raw
    }

    static func lowMemory(_ label: String, progress: String) -> String {
        let parts = progress.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let done = Int(parts[0]), let total = Int(parts[1]),
              total > 0, (0...total).contains(done) else { return label }
        return label + " · " + progress
    }
}
