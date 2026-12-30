import DWorkbench
import SwiftUI

enum WorkflowNodeActivityPresentation {
    static func primaryMessage(_ value: WorkflowCallActivity) -> WorkflowProgressMessage? {
        guard !value.finished else { return nil }
        if value.stage == "saving", value.message?.code == "savingResult" { return value.message }
        if ["cancelling", "releasing", "saving", "waitingForRelease", "queued", "awaitingLowMemoryDecision"].contains(value.stage) {
            return .init("phase." + value.stage)
        }
        guard let message = value.message else { return nil }
        return message.isVideoPhase || message.code == "lowMemorySteps" ? message : nil
    }

    static func secondaryMessage(phase: String, message: WorkflowProgressMessage) -> WorkflowProgressMessage? {
        // The activity bridge also publishes the phase as a progress message.
        // Preserve distinct details (including arguments), without comparing translated text.
        message.code == "phase." + phase && message.arguments.isEmpty ? nil : message
    }
}

struct WorkflowNodeActivityView: View {
    let state: WorkflowCallActivityState
    let nodeID: UUID
    let graphID: UUID
    var scale: CGFloat = 1
    var showsElapsed = true
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        if let value = state.current, value.nodeID == nodeID, value.graphID == graphID {
            if !value.finished && ["queued", "waitingForRelease"].contains(value.stage) {
                Text(workflowText(language, "workflow.status.waitingUnknown"))
                    .font(.system(size: 10 * scale)).foregroundStyle(.workbenchDetail)
            } else {
                let primary = WorkflowNodeActivityPresentation.primaryMessage(value)
                VStack(alignment: .leading, spacing: 3 * scale) {
                    HStack {
                        if !value.finished { ProgressView().controlSize(.mini) }
                        Text(primary.map { workflowProgressText($0, language: language) }
                             ?? workspaceText(language, "phase." + value.phase, value.phase, value.phase))
                    }
                    if primary == nil, let message = value.message {
                        if let detail = WorkflowNodeActivityPresentation.secondaryMessage(phase: value.phase, message: message) {
                            Text(workflowProgressText(detail, language: language)).lineLimit(2)
                        }
                    }
                    else if primary == nil, let progress = value.progress, !progress.isEmpty { Text(progress).lineLimit(2) }
                    if showsElapsed && value.elapsedSeconds >= 0.2 {
                        Text(workspaceText(language, "callElapsed") + String(format: " %.1f s", value.elapsedSeconds)).monospacedDigit()
                    }
                }.font(.system(size: 10 * scale)).foregroundStyle(.workbenchDetail).allowsHitTesting(false)
            }
        }
    }
}
