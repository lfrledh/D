import Testing
@testable import UI

@MainActor
struct HistoricalInstallationIssueTests {
    @Test func archivedPackageFailuresRemainReadable() throws {
        let codes = [
            "model.failure.wanPreparationFilesChanged",
            "model.failure.wanPreparationIncomplete",
            "model.failure.wanPreparedSyncFailed",
            "model.failure.wanProjectionUnsupported",
            "model.failure.wanRecipeMismatch",
            "model.fileFailure.publishWanPackage"
        ]
        let language = UILanguageStore(preferredLanguages: ["en"])
        for key in codes {
            var labels = Set<String>()
            for locale in ["en", "zh-Hans"] {
                try language.select(locale)
                let text = language.text(key, fallback: "", arguments: [
                    "path": "item-145", "cause": "test-824", "systemCode": "E156"
                ])
                #expect(!text.isEmpty && text != key && !text.contains("{"))
                if key == "model.failure.wanPreparationIncomplete" {
                    #expect(text.contains("item-145") && text.contains("test-824"))
                }
                if key == "model.fileFailure.publishWanPackage" { #expect(text.contains("E156")) }
                labels.insert(text)
            }
            #expect(labels.count == 2)
        }
    }
}
