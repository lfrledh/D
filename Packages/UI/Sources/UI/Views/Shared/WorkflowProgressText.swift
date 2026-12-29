import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

/// Runtime events are scoped by the owning controller. Do not promote
/// progress text from another job or infer a phase from elapsed time.
@MainActor func executionStageText(_ value: WorkflowCallActivity?, language: UILanguageStore?) -> String? {
    guard let value, !value.finished else { return nil }
    switch value.stage {
    case "waitingForRelease", "queued", "cancelling", "releasing", "verifyingModel",
         "loadingModel", "loadingTextEncoder", "tokenizing", "preparingContext",
         "loadingTransformer", "loadingVAE", "decoding", "publishing", "awaitingLowMemoryDecision":
        return workspaceText(language, "phase." + value.stage)
    case "reasoning": return workflowText(language, "chat.phase.reasoning")
    case "generatingRaw", "generating": return workflowText(language, "chat.phase.generating")
    case "denoising":
        guard let index = value.candidateIndex, let count = value.candidateCount else {
            return workspaceText(language, "phase.denoising")
        }
        return workflowProgressText(.init("generatingCandidate", [
            "index": String(index), "count": String(count)
        ]), language: language)
    default: return nil
    }
}


@MainActor func workflowProgressText(_ message: WorkflowProgressMessage, language: UILanguageStore?) -> String {
    switch message.code {
    case "videoLoading": return workspaceText(language, "phase.loadingModel")
    case "videoDecoding": return workflowText(language, "workflow.progress.videoDecoding")
    case "videoWriting": return workflowText(language, "workflow.progress.videoWriting")
    case "steps": return message.steps ?? workspaceText(language, "phase.running")
    case "lowMemorySteps":
        return QuickRunStatus.lowMemory(workspaceText(language, "phase.lowMemoryExecution"), progress: message.steps ?? "")
    default: break
    }
    if message.code.hasPrefix("phase.") { return workspaceText(language, message.code) }
    return workflowText(language, "workflow.progress." + message.code, arguments: message.arguments)
}
