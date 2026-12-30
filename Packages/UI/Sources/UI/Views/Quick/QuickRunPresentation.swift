import AppKit
import AVKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

@MainActor enum QuickExportPresentation {
    // Release modal ownership on every exit, before feedback or a collision retry.
    static func choose<T>(dismiss: () -> Void, present: () async throws -> T?) async rethrows -> T? {
        defer { dismiss() }
        return try await present()
    }

    static func run(_ panel: NSSavePanel, owner: NSWindow?) async -> NSApplication.ModalResponse {
        guard let owner, owner.isVisible, owner.attachedSheet == nil else { return .cancel }
        let response = await choose(dismiss: {
            guard owner.isVisible, NSApp.isActive, owner.attachedSheet == nil,
                  NSApp.keyWindow == nil || NSApp.keyWindow === panel else { return }
            owner.makeKey()
        }, present: { await panel.beginSheetModal(for: owner) })
        return response ?? .cancel
    }
}

/// Conversation mode has a separate composer and owns its own stop button.
struct QuickBackgroundStatus: View {
    let quick: QuickGenerationController
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if quick.isRunning, quick.activeCategory != .text {
            Text(QuickRunStatus.text(quick, language: language))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).monospacedDigit()
        }
    }
}

enum QuickStartPresentation {
    static func missingPrompt(_ code: String?) -> Bool {
        code == "workflow.input.promptRequired" || code == "workflow.input.musicRequired"
    }
    static func hideMissingPrompt(_ code: String?, attempted: Bool) -> Bool {
        missingPrompt(code) && !attempted
    }

    static func numberedCopy(_ first: String, number: Int) -> String {
        ProjectSession.ExportSuggestion.numberedCopy(first, number: number)
    }

    static func filename(prompt: String, fallback: String, suffix: String) -> String {
        let stem = GeneratedAssetName.stem(prompt)
        return (stem.isEmpty ? fallback : stem) + "." + suffix
    }
}

struct QuickCollectionStatus {
    enum Action: Equatable { case view, retry }
    let action: Action
    let message: String
    let issue: DIssue?

    @MainActor init?(_ receipt: WorkflowController.CollectionReceipt, viewIssue: DIssue? = nil,
                     language: UILanguageStore?) {
        let key: String
        let cause: DIssue?
        switch receipt {
        case .saved:
            action = .view
            cause = viewIssue
            key = viewIssue == nil ? "quick.collect.saved" : "quick.collect.viewFailed"
        case .failed(_, let failure, _):
            action = .retry
            cause = failure
            key = "quick.collect.failed"
        case .cancelled: return nil
        }
        var arguments = ["project": receipt.target.name]
        issue = cause
        if let cause { arguments["cause"] = workbenchIssueSummary(cause, language: language) }
        let summary = workflowText(language, key, arguments: arguments)
        if case .failed(_, let original, true) = receipt, original.code != "workflow.issue.collectionCopyRetained" {
            message = summary + " " + workflowText(language, "workflow.issue.collectionCopyRetained")
        } else { message = summary }
    }
}
