import SwiftUI
import DWorkbench

/// The App and views share the same code-and-arguments projection.
@MainActor public func workbenchIssueSummary(_ issue: WorkflowIssue, language: UILanguageStore?) -> String {
    workflowText(language, issue.code ?? "workflow.stepStatus.failed", arguments: issue.arguments ?? [:])
}

public struct WorkbenchIssueText: View {
    let raw: String
    var key: String? = nil
    var arguments: [String: String] = [:]
    @Environment(\.dLanguageStore) private var language
    public init(raw: String, key: String? = nil, arguments: [String: String] = [:]) {
        self.raw = raw; self.key = key; self.arguments = arguments
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(workflowText(language, key ?? "workflow.stepStatus.failed", arguments: arguments))
            if key != nil || !arguments.isEmpty {
                DisclosureGroup(consistencyText(language, "error.original")) {
                    if let key {
                        Text(key).textSelection(.enabled)
                        ForEach(arguments.keys.sorted(), id: \.self) { name in
                            Text(name + ": " + (arguments[name] ?? "")).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

extension WorkbenchIssueText {
    /// The same wording for native alerts, with a nested cause resolved instead of left as a placeholder.
    @MainActor public static func summary(raw: String, key: String?, arguments: [String: String],
                                          language: UILanguageStore) -> String {
        guard let key else { return raw }
        return workflowText(language, key, fallback: raw, arguments: arguments)
    }
}

// Captures diagnostics without translating business identity or matching sentences.
extension WorkflowIssue {
    public init(presenting error: any Error, fallbackCode: String) {
        self = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: fallbackCode, arguments: ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
        if code == nil { code = fallbackCode }
    }
}
