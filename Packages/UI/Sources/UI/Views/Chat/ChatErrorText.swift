import SwiftUI

@MainActor
enum ChatErrorText {
    static func display(_ original: String, code: String? = nil, arguments: [String: String] = [:], language: UILanguageStore?) -> String {
        workflowText(language, code ?? "workflow.stepStatus.failed", arguments: arguments)
    }
}
