import DWorkbench
import Foundation
import Testing
@testable import UI

@Suite("Chat product error display")
@MainActor struct ChatErrorTextTests {
    @Test func savedCodeAndArgumentsResolveWithoutInspectingRawSentence() throws {
        let name = "D.ChatErrorText." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: name))
        defer { settings.removePersistentDomain(forName: name) }
        let language = UILanguageStore(settings: settings, preferredLanguages: ["en"])
        let source = WorkflowIssue("私有原始诊断 / raw diagnostic", code: "chat.error.contextBudget", arguments: ["estimatedTokens": "4097", "limit": "4096"])
        let bytes = try JSONEncoder().encode(source)
        let restored = try JSONDecoder().decode(WorkflowIssue.self, from: bytes)
        for locale in ["en", "zh-Hans"] {
            try language.select(locale)
            let text = ChatErrorText.display(restored.reason, code: restored.code, arguments: restored.arguments ?? [:], language: language)
            #expect(text.contains("4097") && text.contains("4096"))
            #expect(!text.contains(source.reason) && !text.contains("{estimatedTokens}"))
            #expect(text == language.text("chat.error.contextBudget", fallback: "MISSING", arguments: restored.arguments ?? [:]))
        }
        #expect(restored == source)
        let imported = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "locale": "fr", "displayName": "Français",
            "strings": ["chat.error.contextBudget": "Budget {estimatedTokens} / {limit}"]])
        try language.select(language.importPack(data: imported))
        #expect(ChatErrorText.display(restored.reason, code: restored.code, arguments: restored.arguments ?? [:], language: language) == "Budget 4097 / 4096")
    }

    @Test func historicalRawTextIsPreservedButNeverUsedAsALookupKey() throws {
        let language = UILanguageStore(preferredLanguages: ["en"])
        for raw in ["部分回答须显式采用后才能进入上下文。", "Use the partial answer explicitly before continuing with it in the context.", "用户🧪 e\u{301} 私有路径 /unknown"] {
            let original = WorkflowIssue(raw)
            let bytes = try JSONEncoder().encode(original)
            let restored = try JSONDecoder().decode(WorkflowIssue.self, from: bytes)
            #expect(restored.reason.utf8.elementsEqual(raw.utf8))
            #expect(restored.code == nil)
            #expect(ChatErrorText.display(restored.reason, language: language) == workflowText(language, "workflow.stepStatus.failed"))
            #expect(ChatErrorText.display(restored.reason, code: "chat.error.adoptPartial", language: language) == workflowText(language, "chat.error.adoptPartial"))
        }
    }

    @Test func revisedErrorsUseStableCodesAndPreserveUserArguments() throws {
        let language = UILanguageStore(preferredLanguages: ["en"])
        for locale in ["en", "zh-Hans"] {
            try language.select(locale)
            for key in ["chat.error.missingTextSnapshot", "chat.error.replayMissingParameters", "modelManagement.local.filesChanged", "modelManagement.prepareEngineUnavailable"] {
                #expect(ChatErrorText.display("unrelated raw text", code: key, language: language) == language.text(key, fallback: "MISSING"))
            }
            let userName = "用户作品 / User work"
            #expect(workflowText(language, "metadata.error.duplicateName", arguments: ["name": userName]).contains(userName))
        }
    }
}
