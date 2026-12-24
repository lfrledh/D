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
            if let video = VideoImportDiagnostic(key, arguments) {
                video.technicalInformation(language)
            } else if key != nil || !arguments.isEmpty {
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

/// The original code remains the technical diagnosis. Import-only facts
/// select the short explanation, including when the error is a nested cause.
@MainActor struct VideoImportDiagnostic {
    let key: String
    let arguments: [String: String]

    init?(_ key: String?, _ arguments: [String: String]) {
        guard !arguments.isEmpty, let key, key.hasPrefix("media.video."),
              arguments["videoImportVariableRate"] == "true" || arguments["videoImportRotation"] != nil ||
              arguments["videoImportStart"] != nil || arguments["videoImportCodec"] != nil else { return nil }
        self.key = key
        self.arguments = arguments
    }

    func summary(_ language: UILanguageStore?) -> String {
        var reasons: [String] = []
        if arguments["videoImportVariableRate"] == "true" {
            reasons.append(workflowText(language, "media.video.import.variableRate"))
        }
        if arguments["videoImportRotation"] != nil {
            reasons.append(workflowText(language, "media.video.import.rotation"))
        }
        if arguments["videoImportStart"] != nil {
            reasons.append(workflowText(language, "media.video.import.start"))
        }
        if let codec = arguments["videoImportCodec"] {
            reasons.append(workflowText(language, "media.video.import.codec", arguments: ["codec": codec]))
        }
        let separator = workflowText(language, "media.video.import.separator")
        return workflowText(language, "media.video.import.unsupported", arguments: ["reason": reasons.joined(separator: separator)])
    }

    func details(_ language: UILanguageStore?) -> String {
        let fields = arguments.keys.sorted().map { $0 + ": " + (arguments[$0] ?? "") }
        return ([workflowText(language, key), key] + fields).joined(separator: "\n")
    }

    func technicalInformation(_ language: UILanguageStore?) -> some View {
        DisclosureGroup(CommonText.technicalInformation.text(language)) {
            Text(details(language)).textSelection(.enabled)
        }
    }
}
