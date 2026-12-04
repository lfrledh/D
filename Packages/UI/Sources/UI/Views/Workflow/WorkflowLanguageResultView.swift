import AppKit
import DWorkbench
import SwiftUI

/// The same region displays the active prefix, terminal handoff and persisted
/// asset. A failed save never makes the in-memory terminal handoff disappear.
struct WorkflowLanguageResultView: View {
    let store: ProjectStore
    let reference: WorkflowAssetReference?
    var transient: WorkflowLanguageContent? = nil
    var streaming = ""
    var end: WorkflowLanguageEnd? = nil
    var outputLimit: Int? = nil
    var pendingSave = false
    @State private var loaded: WorkflowLanguageContent?
    @State private var loadedReference: WorkflowAssetReference?
    @State private var readFailure: WorkflowIssue?
    @State private var failureReference: WorkflowAssetReference?
    @Environment(\.dLanguageStore) private var language
    private var content: WorkflowLanguageContent? {
        transient ?? (reference != nil && loadedReference == reference ? loaded : nil)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let content {
                let response = content.response
                if let answer = response?.finalText, !answer.isEmpty {
                    Text(answer).textSelection(.enabled)
                } else if content.reasoningOnly, let reasoning = response?.reasoningText {
                    Text(workflowText(language, "partial.reasoning")).font(.caption).foregroundStyle(.secondary)
                    Text(reasoning).textSelection(.enabled)
                } else if !content.rawText.isEmpty {
                    Text(workflowText(language, "partial.raw")).font(.caption).foregroundStyle(.secondary)
                    Text(content.rawText).textSelection(.enabled)
                }
                if let end = end ?? content.end, end.interrupted {
                    Text(PartialOutputPresentation.notice(end, reasoningOnly: content.reasoningOnly, outputLimit: outputLimit, language: language))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(workflowText(language, "partial.contract")).font(.caption).foregroundStyle(.secondary)
                }
                if pendingSave { Text(workflowText(language, "partial.notSaved")).font(.caption).foregroundStyle(.red) }
                HStack(spacing: 4) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(response?.finalText?.isEmpty == false ? response!.finalText! : content.rawText, forType: .string)
                    } label: { Image(systemName: "doc.on.doc").font(.system(size: 16)).frame(width: 28, height: 28) }
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).help(CommonText.copy.text(language))
                    .accessibilityLabel(CommonText.copy.text(language))
                    DisclosureGroup(workflowText(language, "partial.details")) {
                        Text(content.rawText).textSelection(.enabled)
                        if let terminal = end ?? content.end, terminal.diagnostic != nil { Text(terminal.noticeKey(reasoningOnly: content.reasoningOnly)).font(.caption).textSelection(.enabled) }
                    }.font(.caption)
                }
            } else if !streaming.isEmpty {
                Text(streaming).textSelection(.enabled)
            } else if reference != nil, failureReference == reference, let readFailure {
                WorkbenchIssueText(raw: readFailure.reason, key: readFailure.code, arguments: readFailure.arguments ?? [:]).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: reference) {
            loaded = nil; loadedReference = nil; readFailure = nil; failureReference = nil
            guard let reference else { return }
            do {
                let value = try await store.workflowLanguageContent(reference)
                try Task.checkCancellation()
                loaded = value; loadedReference = reference
            }
            catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                readFailure = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed"); failureReference = reference
            }
        }
    }
}

/// Call-scoped projection shared by the overview and concrete result page.
/// Reading stream state here keeps token updates out of the canvas parent.
struct WorkflowCallLanguageResultView: View {
    let controller: WorkflowController
    let record: WorkflowPlanCallRecord

    var body: some View {
        let value = WorkflowCallLanguagePresentation(record: record,
            presentedRunID: controller.presentedLanguageRunID,
            presentedStepID: controller.presentedLanguageStepID,
            presented: controller.presentedLanguageResult,
            activeRunID: controller.activePresentationRun?.id,
            streamingStepID: controller.streamingStepID,
            streaming: controller.visibleStreamingText)
        WorkflowLanguageResultView(store: controller.services.store,
            reference: record.step.outputs["raw"]?.asset,
            transient: value.transient, streaming: value.streaming,
            end: record.step.languageEnd, pendingSave: value.pendingSave)
            .id(record.address).id(record.id)
    }
}

struct WorkflowCallLanguagePresentation {
    let transient: WorkflowLanguageContent?
    let streaming: String
    let pendingSave: Bool

    init(record: WorkflowPlanCallRecord, presentedRunID: UUID?, presentedStepID: UUID?,
         presented: WorkflowLanguageContent?, activeRunID: UUID?, streamingStepID: UUID?,
         streaming: String) {
        transient = presentedRunID == record.address.runID && presentedStepID == record.id ? presented : nil
        self.streaming = activeRunID == record.address.runID && streamingStepID == record.id ? streaming : ""
        // Another call's pending publication must not relabel this saved result.
        pendingSave = record.step.status == .saving
    }
}

enum PartialOutputPresentation {
    @MainActor static func notice(_ end: WorkflowLanguageEnd, reasoningOnly: Bool,
                                  outputLimit: Int?, language: UILanguageStore?) -> String {
        if end.cause == .length, reasoningOnly, let outputLimit, outputLimit > 0 {
            return workflowText(language, "chat.notice.outputLimitDuringThinking", arguments: ["limit": String(outputLimit)])
        }
        return workflowText(language, key(end, reasoningOnly: reasoningOnly))
    }

    static func key(_ end: WorkflowLanguageEnd, reasoningOnly: Bool) -> String {
        end.noticeKey(reasoningOnly: reasoningOnly)
    }
}
