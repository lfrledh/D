import DInference
import Foundation

struct WorkflowSaveFailure: LocalizedError {
    let reason: String
    var languageEnd: WorkflowLanguageEnd? = nil
    var presentationArguments: [String: String] = [:]
    init(reason: String, languageEnd: WorkflowLanguageEnd? = nil) {
        self.reason = reason; self.languageEnd = languageEnd
    }
    init(cause: any Error, languageEnd: WorkflowLanguageEnd? = nil) {
        self.reason = cause.localizedDescription; self.languageEnd = languageEnd
        self.presentationArguments = DIssue.causeArguments(for: cause)
    }
    var errorDescription: String? { "计算结果仍保留，保存未完成：\(reason)。恢复磁盘后重试保存，不必重新推理。" }
}

/// A failed image calculation has no replacement result to publish. Keep its
/// authoritative failure distinct from the failure to save that history.
struct WorkflowImageHistoryFailure: LocalizedError {
    let failure: InferenceFailure
    let saveReason: String
    let saveIssue: DIssue
    let presentationArguments: [String: String]

    init?(failure: any Error, saving: any Error) {
        guard let failure = failure as? InferenceFailure else { return nil }
        switch failure {
        case .inputIntegrityChanged, .resourceCleanupUnconfirmed, .memoryPressureStopped: break
        default: return nil
        }
        self.failure = failure
        saveReason = (saving as? WorkflowSaveFailure)?.reason ?? saving.localizedDescription
        if let wrapped = saving as? WorkflowSaveFailure, let code = wrapped.presentationArguments["causeCode"] {
            let arguments = wrapped.presentationArguments.reduce(into: [String: String]()) { result, item in
                if item.key.hasPrefix("cause.") { result[String(item.key.dropFirst(6))] = item.value }
            }
            saveIssue = .init(saveReason, code: code, arguments: arguments)
        } else {
            saveIssue = DIssue.presentation(for: saving) ?? .init(saveReason, code: "workflow.status.pendingSave")
        }
        presentationArguments = DIssue.causeArguments(for: saveIssue, name: "saveCause")
    }
    var errorDescription: String? { "\(failure.localizedDescription)\n失败记录保存错误：\(saveReason)" }
}
