import AppKit
import DInference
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
    @State private var readFailure: DIssue?
    @State private var failureReference: WorkflowAssetReference?
    @Environment(\.dLanguageStore) private var language
    private var content: WorkflowLanguageContent? {
        transient ?? (reference != nil && loadedReference == reference ? loaded : nil)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let content {
                let response = content.response
                let answerNotice = PartialOutputPresentation.answerNotice(response: response, end: end ?? content.end,
                    outputLimit: outputLimit, hasUnseparatedContent: response == nil && !content.rawText.isEmpty)
                if let answerNotice, answerNotice.emptyAnswer {
                    Label(answerNotice.text(language), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                }
                if let answer = response?.finalText, !answer.isEmpty {
                    Text(answer).textSelection(.enabled)
                } else if content.reasoningOnly, let reasoning = response?.reasoningText {
                    Text(workflowText(language, "partial.reasoning")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    Text(reasoning).textSelection(.enabled)
                } else if !content.rawText.isEmpty {
                    Text(workflowText(language, "partial.raw")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    Text(content.rawText).textSelection(.enabled)
                }
                if let answerNotice, !answerNotice.emptyAnswer {
                    Text(answerNotice.text(language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if let end = end ?? content.end, end.interrupted {
                    if answerNotice?.emptyAnswer != true {
                        Text(PartialOutputPresentation.notice(end, reasoningOnly: content.reasoningOnly, outputLimit: outputLimit, language: language))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                    Text(workflowText(language, "partial.contract")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if pendingSave { Text(workflowText(language, "partial.notSaved")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red) }
                HStack(spacing: 4) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(response?.finalText?.isEmpty == false ? response!.finalText! : content.rawText, forType: .string)
                    } label: { Image(systemName: "doc.on.doc").font(.system(size: 16)).frame(width: 28, height: 28) }
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).help(CommonText.copy.text(language))
                    .accessibilityLabel(CommonText.copy.text(language))
                    DisclosureGroup(workflowText(language, "partial.details")) {
                        Text(content.rawText).textSelection(.enabled)
                        if let terminal = end ?? content.end, terminal.diagnostic != nil { Text(terminal.noticeKey(reasoningOnly: content.reasoningOnly)).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) }
                    }.workbenchSheetFont(WorkbenchDesign.Font.caption)
                }
            } else if !streaming.isEmpty {
                Text(streaming).textSelection(.enabled)
            } else if reference != nil, failureReference == reference, let readFailure {
                WorkbenchIssueText(raw: readFailure.reason, key: readFailure.code, arguments: readFailure.arguments ?? [:]).workbenchSheetFont(WorkbenchDesign.Font.caption)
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
            reference: record.step.outputs["raw"]?.asset ?? record.step.outputs["output"]?.asset,
            transient: value.transient, streaming: value.streaming,
            end: record.step.languageEnd, outputLimit: record.step.node.languageOutputLimit,
            pendingSave: value.pendingSave)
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
    struct AnswerNotice: Equatable {
        let emptyAnswer: Bool
        let keys: [String]
        var limit: Int?

        @MainActor func text(_ language: UILanguageStore?) -> String {
            let arguments = ["limit": limit.map(String.init) ?? workflowText(language, "files.unknown")]
            return keys.map { workflowText(language, $0, arguments: arguments) }.joined(separator: " ")
        }
    }

    static func answerNotice(response: TextResponse?, end: WorkflowLanguageEnd?, outputLimit: Int?,
                             hasUnseparatedContent: Bool = false) -> AnswerNotice? {
        guard !hasUnseparatedContent else { return nil }
        if let answer = response?.finalText, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if response?.reasoningEnd == .budget {
                let limit = response?.effectiveThinkingBudgetTokens
                return AnswerNotice(emptyAnswer: false, keys: ["chat.notice.thinkingBudgetReached"], limit: limit)
            }
            return nil
        }
        let prefix = "chat.notice.noAnswer"
        switch end?.cause {
        case .stopped: return AnswerNotice(emptyAnswer: true, keys: ["partial.stoppedReasoning"])
        case .pressureStopped: return AnswerNotice(emptyAnswer: true, keys: ["memory.pressureStopped"])
        case .executionError: return AnswerNotice(emptyAnswer: true, keys: ["partial.interruptedReasoning"])
        case .cleanupUnconfirmed, .inputIntegrity, .invalidOutput, .unknown:
            if let end { return AnswerNotice(emptyAnswer: true, keys: [prefix, end.noticeKey()]) }
        default: break
        }
        if response?.reasoningEnd == .budget, let limit = response?.effectiveThinkingBudgetTokens {
            return AnswerNotice(emptyAnswer: true, keys: [prefix, "chat.notice.noAnswerAfterBudget"], limit: limit)
        }
        if end?.cause == .length || response?.finishReason == .length {
            if response?.reasoningEnd == .notEnded || (response?.reasoningEnd == nil && response?.reasoningText?.isEmpty == false) {
                if let outputLimit, outputLimit > 0 {
                    return AnswerNotice(emptyAnswer: true, keys: [prefix, "chat.notice.outputLimitDuringThinking"], limit: outputLimit)
                }
                return AnswerNotice(emptyAnswer: true, keys: [prefix, "partial.lengthReasoning"])
            }
            return AnswerNotice(emptyAnswer: true, keys: [prefix, "partial.length"])
        }
        if response?.finishReason == .stop || end?.cause == .completed {
            return AnswerNotice(emptyAnswer: true, keys: [prefix, "chat.notice.noAnswerAfterStop"])
        }
        return AnswerNotice(emptyAnswer: true, keys: [prefix])
    }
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
