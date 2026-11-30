import SwiftUI
import DWorkbench

struct WorkbenchIssueText: View {
    let raw: String
    var key: String? = nil
    var arguments: [String: String] = [:]
    @Environment(\.dLanguageStore) private var language
    var body: some View {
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

// Captures diagnostics without translating business identity or matching sentences.
extension WorkflowIssue {
    init(presenting error: any Error, fallbackCode: String) {
        self = WorkflowIssue.presentation(for: error) ?? WorkflowIssue(error.localizedDescription, code: fallbackCode, arguments: ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
        if code == nil { code = fallbackCode }
    }
}
