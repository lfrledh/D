import Foundation
import Testing
@testable import UI

@MainActor
struct WorkbenchFeatureHelpTests {
    @Test(arguments: ["zh-Hans", "en"])
    func oneRowPerTitleKeepsEveryFeatureAndDistinctExplanation(locale: String) throws {
        let language = UILanguageStore(preferredLanguages: [locale])
        let topics = WorkbenchFeatures.topics(query: "", language: language)
        #expect(Set(topics.map(\.title)).count == topics.count)
        let ids = topics.flatMap { $0.details(preferredID: nil, language: language) }.flatMap(\.featureIDs)
        #expect(ids.sorted() == WorkbenchFeatures.all.map(\.id).sorted())

        let workflow = try #require(WorkbenchGuideTopic.current(in: topics, preferredID: "FLOW-MORE"))
        #expect(workflow.id == "FLOW-SELECT")
        let details = workflow.details(preferredID: "FLOW-MORE", language: language)
        #expect(details.map(\.id) == ["FLOW-MORE", "FLOW-SELECT"])
        #expect(details.first?.copy.purpose == WorkbenchFeatures.purpose("FLOW-MORE", language: language))

        let assets = try #require(WorkbenchGuideTopic.current(in: topics, preferredID: "TAB-QUICK-LEFT-ASSETS"))
        let shared = assets.details(preferredID: nil, language: language)
        #expect(shared.count == 1)
        #expect(shared.first?.featureIDs == ["TAB-WORKFLOW-LEFT-ASSETS", "TAB-QUICK-LEFT-ASSETS"])
    }

    @Test(arguments: ["流程设置", "Workflow Settings"])
    func searchRetainsAliasesOfMergedCommands(query: String) throws {
        let language = UILanguageStore(preferredLanguages: ["en"])
        let topics = WorkbenchFeatures.topics(query: query, language: language)
        let current = try #require(WorkbenchGuideTopic.current(in: topics, preferredID: "FLOW-MORE"))
        #expect(current.id == "FLOW-MORE")
        #expect(WorkbenchGuideTopic.current(in: topics, preferredID: "APP-PROJECT")?.id == topics.first?.id)
        #expect(WorkbenchGuideTopic.current(in: [], preferredID: current.id) == nil)
    }

    @Test func pageStartsAreBrowsableAndDoNotPinAnOccurrence() {
        let topics = WorkbenchFeatures.topics(query: "", language: UILanguageStore(preferredLanguages: ["en"]))
        #expect(WorkbenchGuideTopic.current(in: topics, preferredID: nil)?.id == "APP-PROJECT")
        for (workflow, chat, id) in [(true, false, "FLOW-SELECT"), (false, true, "TAB-CHAT-LEFT-CHATS"),
                                     (false, false, "QUICK-MODALITY")] {
            let value = WorkbenchHelpPresentation.workspace(workflow: workflow, chat: chat)
            #expect(value.initialFeatureID == id)
            #expect(value.featureID == nil && value.context == nil && value.token == nil)
            #expect(WorkbenchGuideTopic.current(in: topics, preferredID: value.initialFeatureID)?.id == id)
        }
        for (owner, id) in [("window", "APP-SETTINGS"), ("library:fixture", "LIB-SEARCH"),
                            ("models:fixture:resources", "MENU-RESOURCES-MODELS"),
                            ("models:fixture:downloads", "MODELS-DOWNLOAD")] {
            let value = WorkbenchHelpPresentation.panel(owner: owner)
            #expect(value.initialFeatureID == id)
            #expect(WorkbenchGuideTopic.current(in: topics, preferredID: value.initialFeatureID)?.id == id)
        }
        let specific = WorkbenchHelpPresentation.panel(owner: "window", initialFeatureID: "SETTINGS-LANGUAGE")
        #expect(specific.initialFeatureID == "SETTINGS-LANGUAGE")
    }

    @Test func noticeComponentsDoNotReplaceFileIdentities() {
        let paths = [
            "Chat-Third-Party-Notices.txt": "D UI", "Mermaid/LICENSE": "Mermaid",
            "Mermaid/THIRD-PARTY-NOTICES.txt": "Mermaid",
            "Licenses/h3-MIT.txt": "h3", "Licenses/h3-THIRD_PARTY_NOTICES.md": "h3",
            "provider/Patches/LTX-MIT-LICENSE.txt": "LTX",
            "Licenses/native/SOURCES.json": "ExternalVideoEngine",
            "Licenses/native/xz-5.8.3/COPYING": "xz-5.8.3",
            "python/lib/python3.12/_D_runtime_notices/LICENSE.liblzma.txt": "liblzma",
            "tqdm/licenses/LICENCE": "tqdm",
            "python/site-packages/tokenizers-0.22.2.dist-info/licenses/LICENSE": "tokenizers-0.22.2",
            "Licenses/compiler-rt.txt": "compiler-rt", "runtime-origin.json": "ExternalVideoEngine"
        ]
        for (path, component) in paths {
            let group = path.hasPrefix("Chat-") || path.hasPrefix("Mermaid/") ? "D UI" : "ExternalVideoEngine"
            let file = WorkbenchNoticeFile(group: group, relativePath: path, root: URL(fileURLWithPath: "/"),
                                           byteCount: nil, sha256: nil)
            #expect(file.componentName == component)
            #expect(!file.documentName.contains("/"))
            #expect(file.id == group + ":" + path)
        }
    }
}
