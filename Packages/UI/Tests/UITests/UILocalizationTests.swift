import Darwin
import Foundation
import Observation
import Synchronization
import Testing
@testable import UI
@testable import DWorkbench

@Suite(.serialized) @MainActor
struct UILocalizationTests {
    @Test func everyRegisteredChoiceIsLocalized() throws {
        let registry = WorkflowRegistry.standard
        var definitions = registry.definitions
        if let rewrite = registry.operation("d.text.rewrite")?.definition {
            for record in CompiledTextRegistration.all {
                var node = rewrite.makeNode()
                node.parameters["modelID"] = .text("text:" + record.revision)
                definitions.append(try #require(registry.definition(for: node)))
            }
        }
        #if DEBUG
        definitions += CreativeOperations.all.map(\.definition)
        #endif
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let store = UILanguageStore(preferredLanguages: ["en"])
        for locale in ["en", "zh-Hans"] {
            let file = root.appendingPathComponent("Sources/UI/Resources/Localization/" + locale + ".json")
            let strings = try LanguagePackCodec.decodeBuiltIn(Data(contentsOf: file)).strings
            try store.select(locale)
            let template = WorkflowFieldDefinition("chatTemplateOverride", "Template", .text(multiline: true), .text(""))
            #expect(WorkflowCanvasPresentation.recordedChoiceTitle(operationID: "sample", field: template,
                value: .text("auto"), language: store) == nil)
            for definition in definitions {
                for field in definition.fields {
                    guard case .choice(let options) = field.kind else { continue }
                    for value in options {
                        let exact = "workflow.operation.\(definition.id).field.\(field.id).choice.\(value)"
                        let shared = WorkflowCanvasPresentation.sharedChoiceKey(fieldID: field.id, value: value)
                        let expected = try #require(strings[exact] ?? strings[shared], "\(locale) \(exact)")
                        #expect(!expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        #expect(WorkflowCanvasPresentation.choiceTitle(operationID: definition.id, fieldID: field.id,
                            value: value, language: store) == expected)
                    }
                }
            }
        }
    }

    @Test func everySharedMenuTextExistsInBothProductionPacks() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let resources = packageRoot.appendingPathComponent("Sources/UI/Resources/Localization")
        let store = UILanguageStore(preferredLanguages: ["en"])
        for locale in ["en", "zh-Hans"] {
            let file = resources.appendingPathComponent(locale + ".json")
            let pack = try LanguagePackCodec.decodeBuiltIn(Data(contentsOf: file))
            try store.select(locale)
            for item in CommonText.allCases {
                let expected = try #require(pack.strings[item.rawValue])
                #expect(!expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(item.text(store) == expected)
            }
        }
    }

    @Test func modelFileConsentAndCleanupCopyLoadsThroughTheActualLanguageStore() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        let copy: [(key: String, english: String, chinese: String)] = [
            ("modelManagement.local.lowMemoryCopyRequired", "This low-memory method needs prepared model files. Choose “Copy to Model Library”.", "此低内存运行方式需要处理模型文件，请选择“复制到模型库”。"),
            ("modelManagement.local.aceDerived", "The copy includes all files required by this model and its F32 layer files. Both the original-format files and prepared layers are kept for reuse.", "副本包含此模型所需的全部文件及 F32 分层权重。原格式文件和分层文件均会保留，以供复用。"),
            ("modelManagement.local.destination", "Destination", "目标位置"),
            ("modelManagement.local.retainedBytes", "Size kept after preparation", "完成后保留大小"),
            ("modelManagement.local.additionalBytes", "Estimated additional space", "预计新增占用"),
            ("modelManagement.local.requiredSpace", "Free space needed during preparation", "处理所需空闲空间"),
            ("modelManagement.local.availableSpace", "Available space on destination volume", "目标卷可用空间"),
            ("modelManagement.local.originalPreparationNotice", "The original files can be used by methods that read them directly. If a low-memory method needs prepared weight files, you’ll first be asked to confirm “Copy to Model Library”.", "原文件可用于直接读取的运行方式。若所选低内存方式需要制作权重文件，会先请你确认“复制到模型库”。"),
            ("modelManagement.clearPrepared", "Clean Rebuildable Low-Memory Files…", "清理可重建的低内存文件…"),
            ("modelManagement.clearPreparedHelp", "This removes only the low-memory files that can be prepared again for this model. The complete model files and your results are kept. The app will prepare the low-memory files again when needed.", "仅删除此模型可重新准备的低内存文件，保留完整模型文件及结果。下次需要时会重新准备。"),
        ]
        for locale in ["en", "zh-Hans"] {
            try store.select(locale)
            for value in copy {
                #expect(workflowText(store, value.key) == (locale == "en" ? value.english : value.chinese))
            }
        }
        #expect(store.diagnostics.isEmpty)
    }

    @Test func appFailureSummaryIncludesTypedCauseInBothLanguages() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        let cause = ProjectStoreError.unsafePath("demo.dproject")
        let issue = DIssue("original raw", code: "app.startup.quickUnavailable", arguments: DIssue.causeArguments(for: cause))
        let en = workbenchIssueSummary(issue, language: store)
        #expect(en.contains("demo.dproject") && en.contains("unsafe") && !en.contains("original raw"))
        try store.select("zh-Hans")
        let zh = workbenchIssueSummary(issue, language: store)
        #expect(zh.contains("demo.dproject") && zh.contains("不安全"))
        #expect(issue.arguments?["causeCode"] == "project.failure.unsafePath")
    }
    @Test func newProjectNamesFollowCreationLanguageAndColdReadKeepsUserNames() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("creation-language-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let language = UILanguageStore(preferredLanguages: ["en"])
        for locale in ["en", "zh-Hans"] {
            try language.select(locale)
            let names = ProjectCreationNames(text: { language.text($0, fallback: $1) })
            let url = root.appendingPathComponent(locale + ".dproject")
            let store = try await ProjectStore.create(at: url, name: "用户指定 Project", creationNames: names)
            let initial = await store.snapshot()
            #expect(initial.documents.first?.name == language.text("project.creation.initialDocument", fallback: "MISSING"))
            #expect(initial.name == "用户指定 Project")
            let id = try #require(initial.documents.first?.id)
            _ = try await store.renameDocument(id: id, name: "图像探索")
            let saved = await store.snapshot()
            try await store.close()
            try language.select(locale == "en" ? "zh-Hans" : "en")
            let reopened = try await ProjectStore.open(at: url, creationNames: .init(text: { language.text($0, fallback: $1) }))
            #expect(await reopened.snapshot() == saved)
            try await reopened.close()
        }
    }

    @Test func completeJapaneseFixtureLoadsByResourceDiscoveryWithoutBusinessChanges() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("language-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = UILanguageStore(preferredLanguages: ["en"])
        let encoder = JSONEncoder()
        // Use the exact production language resource, with every placeholder kept.
        let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let resources = packageRoot.appendingPathComponent("Sources/UI/Resources/Localization")
        let english = try LanguagePackCodec.decodeBuiltIn(Data(contentsOf: resources.appendingPathComponent("en.json")))
        for locale in ["en", "zh-Hans"] {
            try FileManager.default.copyItem(at: resources.appendingPathComponent(locale + ".json"), to: root.appendingPathComponent(locale + ".json"))
        }
        let japanese = LanguagePack(schemaVersion: 1, locale: "ja", displayName: "日本語",
            strings: english.strings.mapValues { "［日本語］" + $0 })
        try encoder.encode(japanese).write(to: root.appendingPathComponent("ja.json"))
        try Data("{\"entries\":[]}".utf8).write(to: root.appendingPathComponent("WorkbenchFeatureHelp.json"))
        let names = UILanguageStore.bundledResources(in: root)
        #expect(names == ["en", "ja", "zh-Hans"])
        let store = UILanguageStore(settings: nil, directory: nil, preferredLanguages: ["ja"],
            builtInData: { try Data(contentsOf: root.appendingPathComponent($0 + ".json")) }, builtInResources: names)
        #expect(store.effectiveLanguageIdentifier == "ja")
        #expect(store.diagnostics.isEmpty)
        for (key, value) in japanese.strings {
            #expect(store.text(key, fallback: "MISSING") == value)
            #expect(source.text(key, fallback: "MISSING") == english.strings[key])
        }
        // This fixture is never copied into the shipping App. Untrusted external
        // imports retain their bounded validation; no DEBUG injection is used.
        #expect(throws: LanguagePackValidationError.tooManyEntries) {
            try LanguagePackCodec.decode(encoder.encode(LanguagePack(schemaVersion: 1, locale: "ja", displayName: "日本語", strings: english.strings.mapValues { _ in "test" })), english: english)
        }
    }

    @Test func startupDiagnosticsKeepTypedCausesAndFollowLanguageIncludingBrokenBuiltIns() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        let invalid = UILanguageDiagnostic(.externalInvalid, name: "user-pack.json", detail: "exact original diagnostic")
        #expect(invalid.summary(store) == "The language pack “user-pack.json” cannot be used. Check the file or import it again.")
        try store.select("zh-Hans")
        #expect(invalid.summary(store) == "无法使用语言包“user-pack.json”。请检查文件或重新导入。")
        #expect(invalid.technicalDetails == "user-pack.json\nexact original diagnostic")
        let data = pack(locale: "fr", displayName: "Français", strings: ["unused.KEY": "user value"])
        _ = try store.importPack(data: data)
        let unknown = try #require(store.diagnostics.first { $0.reason == .unknownKeys })
        #expect(!unknown.summary(store).contains("unused.KEY"))
        #expect(unknown.technicalDetails.contains("unused.KEY = user value"))
        let broken = UILanguageStore(settings: nil, directory: nil, preferredLanguages: ["en"],
            builtInData: { _ in throw CocoaError(.fileReadNoPermission) })
        #expect(broken.diagnostics.count == 2)
        #expect(broken.diagnostics.allSatisfy { $0.reason == .builtInRead && $0.detail != nil })
        #expect(broken.diagnostics[0].summary(broken) == "The built-in language file could not be read: en.")
        #expect(broken.text("any.key", fallback: "Readable fallback") == "Readable fallback")
        let malformed = UILanguageStore(settings: nil, directory: nil, preferredLanguages: ["en"],
            builtInData: { _ in Data("{broken".utf8) })
        #expect(malformed.diagnostics.allSatisfy { $0.reason == .builtInInvalid && $0.detail != nil })
        let extraOnly = UILanguageStore(settings: nil, directory: nil, preferredLanguages: ["en"],
            builtInData: { name in
                pack(locale: name, displayName: name,
                     strings: name == "en" ? ["known": "Known"] : ["known": "已知", "extra": "额外"])
            })
        let extra = try #require(extraOnly.diagnostics.first)
        #expect(extra.reason == .builtInInvalid && extra.technicalDetails.contains("extra: extra"))
        #expect(!extra.summary(extraOnly).contains("missing required"))
    }
    @Test func speechStatusUsesTheServicesLocaleAdmissionAndLiveLanguage() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        for locale in ["en-US", "en_US", "zh_CN", "zh_Hans_CN"] {
            let unavailable = ChatSpeechCapability(localeIdentifier: locale, authorization: .authorized,
                recognizerAvailable: false, supportsOnDeviceRecognition: true)
            #expect(!unavailable.canTranscribeLocally)
            #expect(ChatSpeechCapabilityPresentation.statusKey(unavailable) == "chat.speechPanel.recognizerCurrentlyUnavailable")
            let ready = ChatSpeechCapability(localeIdentifier: locale, authorization: .authorized,
                recognizerAvailable: true, supportsOnDeviceRecognition: true)
            #expect(ready.canTranscribeLocally && ChatSpeechCapabilityPresentation.statusKey(ready) == "chat.speechPanel.readyToTranscribe")
        }
        let unsupported = ChatSpeechCapability(localeIdentifier: "fr_FR", authorization: .authorized,
            recognizerAvailable: true, supportsOnDeviceRecognition: true)
        #expect(ChatSpeechCapabilityPresentation.statusKey(unsupported) == "chat.speechPanel.offlineResourcesUnavailableForThisLanguage")
        #expect(store.text("chat.speechPanel.dismissTranscript", fallback: "missing") == "Do Not Use This Transcription")
        try store.select("zh-Hans")
        #expect(store.text("chat.speechPanel.dismissTranscript", fallback: "missing") == "不采用本次转写结果")
    }

    @Test func invalidLanguagePackIssueFollowsLanguageWithoutInstallingOrChangingIdentity() throws {
        let store = UILanguageStore(preferredLanguages: ["en"]), before = store.availableLanguages
        var failure: LanguageSettingsIssue?
        do { _ = try store.importPack(data: Data("{broken".utf8)); Issue.record("Invalid JSON was installed") }
        catch { failure = LanguageSettingsIssue(error) }
        let issue = try #require(failure)
        #expect(issue.summary(store) == "The language pack has a format error. Check its JSON content.")
        try store.select("zh-Hans")
        #expect(issue.summary(store) == "语言包格式有误，请检查 JSON 内容。")
        #expect(issue.diagnostic == "The language pack is not valid JSON.")
        #expect(store.availableLanguages.map(\.id) == before.map(\.id))
        #expect(store.availableLanguages.filter { $0.id != UILanguageStore.systemIdentifier } == before.filter { $0.id != UILanguageStore.systemIdentifier })
        let argument = LanguageSettingsIssue(LanguagePackValidationError.placeholderMismatch("user.KEY.中文"))
        #expect(argument.summary(store).contains("user.KEY.中文"))
        try store.select("en")
        #expect(argument.summary(store).contains("user.KEY.中文"))
    }

    @Test func partialOutputAndTipKeysLoadThroughTheActualLanguageStore() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        #expect(store.text("partial.length", fallback: "missing") == "The output limit was reached before the answer was complete. Increase “Maximum output tokens” and regenerate.")
        #expect(store.text("tips.purchase", fallback: "missing", arguments: ["price": "TEST 0.99"]) == "Tip TEST 0.99")
        try store.select("zh-Hans")
        #expect(store.text("partial.length", fallback: "missing") == "已达到输出上限，回答未完整生成。可提高“输出 token 上限”后重新生成。")
        #expect(store.text("tips.purchase", fallback: "missing", arguments: ["price": "TEST 0.99"]) == "打赏 TEST 0.99")
        #expect(store.diagnostics.isEmpty)
    }
    @Test
    func warmSystemResolutionObservesImportedFamilyThenExactLanguage() throws {
        let store = UILanguageStore(preferredLanguages: ["fr-FR"])
        #expect(store.text("workflow.action.save", fallback: "fallback") == "Save")
        #expect(store.effectiveLanguageIdentifier == "en")
        let importedChange = Mutex(false)
        withObservationTracking {
            _ = store.text("workflow.action.save", fallback: "fallback")
        } onChange: { importedChange.withLock { $0 = true } }
        try store.importPack(data: pack(locale: "fr-CA", displayName: "Français Canada",
                                       strings: ["workflow.action.save": "Enregistrer CA"]))
        #expect(importedChange.withLock { $0 })
        #expect(store.selection == UILanguageStore.systemIdentifier)
        #expect(store.effectiveLanguageIdentifier == "fr-CA")
        #expect(store.text("workflow.action.save", fallback: "fallback") == "Enregistrer CA")
        try store.importPack(data: pack(locale: "fr-FR", displayName: "Français France",
                                       strings: ["workflow.action.save": "Enregistrer FR"]))
        #expect(store.effectiveLanguageIdentifier == "fr-FR")
        #expect(store.text("workflow.action.save", fallback: "fallback") == "Enregistrer FR")
    }

    @Test
    func warmResolutionKeepsSelectionAndSameLanguageContentObservable() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        #expect(store.text("workflow.action.save", fallback: "fallback") == "Save")
        let selectionChange = Mutex(false)
        withObservationTracking {
            _ = store.text("workflow.action.save", fallback: "fallback")
        } onChange: { selectionChange.withLock { $0 = true } }
        try store.select("zh-Hans")
        #expect(selectionChange.withLock { $0 })
        #expect(store.text("workflow.action.save", fallback: "fallback") == "保存")
        let contentChange = Mutex(false)
        withObservationTracking {
            _ = store.text("workflow.action.save", fallback: "fallback")
        } onChange: { contentChange.withLock { $0 = true } }
        store.testingBuiltIn(.init(schemaVersion: 1, locale: "zh-Hans", displayName: "中文",
                                  strings: ["workflow.action.save": "同语言更新"]))
        #expect(contentChange.withLock { $0 })
        #expect(store.text("workflow.action.save", fallback: "fallback") == "同语言更新")
        #expect(store.text("workflow.action.cancel", fallback: "fallback") == "Cancel")
    }

    @Test func menuRestartHintAndAboutUseBothBuiltInPacks() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        for (locale, hint, notices, version) in [
            ("en", "Menu names provided by macOS change after you reopen the app.", "Third-Party Notices", "Version {version} ({build})"),
            ("zh-Hans", "重新打开应用后，系统提供的菜单名称才会切换语言。", "第三方声明", "版本 {version}（{build}）")
        ] {
            try store.select(locale)
            #expect(workflowText(store, "language.menuRestart") == hint)
            #expect(workflowText(store, "notices.title") == notices)
            let pattern = workflowText(store, "build.version")
            #expect(pattern == version)
            #expect(!WorkbenchBuildInfo.formatted(pattern).contains("{"))
        }
    }

    @Test func appLanguagesTrackValidSelectionsAndWithdrawAfterReopen() throws {
        let suite = "D.UILocalization.Menu.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        func languages() -> [String]? {
            settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String]
        }
        let store = UILanguageStore(settings: settings, preferredLanguages: ["zh-CN"], appLanguageDomain: suite)
        #expect(languages() == nil)
        let imported = try store.importPack(data: pack(locale: "fr-CA", displayName: "Français", strings: [:]))
        try store.select(imported)
        #expect(languages() == ["fr-CA"])
        try store.select("zh-hans")
        #expect(languages() == ["zh-Hans"])
        try store.select("en")
        expectFailure { try store.select("missing") }
        #expect(languages() == ["en"])
        let reopened = UILanguageStore(settings: try #require(UserDefaults(suiteName: suite)),
                                       preferredLanguages: ["zh-CN"], appLanguageDomain: suite)
        #expect(reopened.effectiveLanguageIdentifier == "en")
        try reopened.select(UILanguageStore.systemIdentifier)
        #expect(languages() == nil)
        #expect(reopened.effectiveLanguageIdentifier == "zh-Hans")
    }

    @Test func preexistingAppLanguagesAreNeverAdoptedEvenWhenEqual() throws {
        let suite = "D.UILocalization.External.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        settings.set(["en"], forKey: "AppleLanguages")
        let store = UILanguageStore(settings: settings, preferredLanguages: ["zh-CN"], appLanguageDomain: suite)
        for choice in ["en", UILanguageStore.systemIdentifier] {
            try store.select(choice)
            #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["en"])
        }
    }

    @Test func priorMenuLanguageRestoredAfterExplicitSwitchAndReopen() throws {
        let suite = "D.UILocalization.Preserve.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        settings.set(["zh-Hans", "fr"], forKey: "AppleLanguages")
        let store = UILanguageStore(settings: settings, appLanguageDomain: suite)
        try store.select("en")
        #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["en"])
        let reopened = UILanguageStore(settings: settings, appLanguageDomain: suite)
        try reopened.select(UILanguageStore.systemIdentifier)
        #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["zh-Hans", "fr"])
    }

    @Test func externalChangeRevokesOwnershipBeforeAnotherSelectionOrWithdrawal() throws {
        let suite = "D.UILocalization.Changed.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let store = UILanguageStore(settings: settings, preferredLanguages: ["en"], appLanguageDomain: suite)
        try store.select("en")
        settings.set(["en", "fr"], forKey: "AppleLanguages")
        let reopened = UILanguageStore(settings: settings, appLanguageDomain: suite)
        #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["en", "fr"])
        try reopened.select("zh-Hans")
        #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["zh-Hans"])
        settings.set(["en"], forKey: "AppleLanguages")
        try store.select(UILanguageStore.systemIdentifier)
        #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["en"])
    }

    @Test func savedLanguageMigratesOnceAndExternalRemovalSurvivesRelaunches() throws {
        let suite = "D.UILocalization.Migration.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        settings.set("en", forKey: UILanguageStore.selectionDefaultsKey)
        @MainActor func launch() -> UILanguageStore {
            UILanguageStore(settings: settings, preferredLanguages: ["zh-CN"], appLanguageDomain: suite)
        }
        _ = launch()
        #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["en"])
        settings.removeObject(forKey: "AppleLanguages")
        for _ in 0..<2 {
            let reopened = launch()
            #expect(reopened.selection == "en")
            #expect(settings.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
        }
    }

    @Test
    func builtInsFollowSupportedLanguagesAndFallBackToEnglish() throws {
        let chinese = UILanguageStore(preferredLanguages: ["zh-CN"])
        #expect(chinese.selection == UILanguageStore.systemIdentifier)
        #expect(chinese.effectiveLanguageIdentifier == "zh-Hans")
        #expect(chinese.text("workflow.action.save", fallback: "fallback") == "保存")
        #expect(chinese.diagnostics.isEmpty)

        let unsupported = UILanguageStore(preferredLanguages: ["eo-001"])
        #expect(unsupported.effectiveLanguageIdentifier == "en")
        #expect(unsupported.text("workflow.action.save", fallback: "fallback") == "Save")
        #expect(unsupported.text("missing.key", fallback: "caller fallback") == "caller fallback")
        #expect(unsupported.diagnostics.isEmpty)
    }

    @Test
    func externalPackFallsBackAndNeverUsesUnknownKeys() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        let data = pack(locale: "fr", displayName: "Français", strings: [
            "workflow.action.save": "Enregistrer",
            "unknown.valid-key": "must not be displayed",
        ])
        #expect(try store.importPack(data: data) == "fr")
        try store.select("fr")
        #expect(store.text("workflow.action.save", fallback: "save") == "Enregistrer")
        #expect(store.text("workflow.action.cancel", fallback: "cancel") == "Cancel")
        #expect(store.text("unknown.valid-key", fallback: "safe fallback") == "safe fallback")
        #expect(store.diagnostics.contains { $0.reason == .unknownKeys && $0.technicalDetails.contains("unknown.valid-key") })
    }

    @Test
    func invalidVersionPlaceholderAndSizeLeaveSelectionAndPreferenceUnchanged() throws {
        let suiteName = "D.UILocalization.Invalid.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        let store = UILanguageStore(settings: settings, preferredLanguages: ["en"])
        try store.select("en")
        let originalPreference = settings.string(forKey: UILanguageStore.selectionDefaultsKey)

        expectFailure { try store.importPack(data: pack(
            schemaVersion: 2, locale: "fr", displayName: "Français", strings: [:]
        )) }
        expectFailure { try store.importPack(data: pack(
            locale: "fr", displayName: "Français",
            strings: ["localization.test.message": "Bonjour {name}"]
        )) }
        expectFailure { try store.importPack(data: Data([0xFF, 0xFE, 0x00])) }
        expectFailure { try store.importPack(data: Data("""
            {"schemaVersion":1,"locale":"fr","displayName":"Français","strings":{"workflow.action.save":42}}
            """.utf8)) }
        expectFailure {
            try store.importPack(data: Data(repeating: 0x20, count: LanguagePackLimits.maximumBytes + 1))
        }

        #expect(store.selection == "en")
        #expect(settings.string(forKey: UILanguageStore.selectionDefaultsKey) == originalPreference)
        #expect(!store.availableLanguages.contains { $0.id == "fr" })
    }

    @Test
    func duplicateImportDoesNotReplaceOldFilePackOrPreference() throws {
        let fixture = try fixture("Duplicate")
        defer { fixture.cleanup() }
        let store = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["en"])
        let original = pack(locale: "fr-FR", displayName: "Français", strings: [
            "workflow.action.save": "Enregistrer",
            "future.module.title": "Conservé mais inutilisé",
        ])
        #expect(try store.importPack(data: original) == "fr-FR")
        try store.select("fr-FR")
        let preference = fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey)
        let destination = fixture.directory.appendingPathComponent("fr-FR.json")

        let replacement = pack(locale: "fr-FR", displayName: "Remplacement", strings: [
            "workflow.action.save": "Remplacer",
        ])
        expectFailure { try store.importPack(data: replacement) }

        #expect(try Data(contentsOf: destination) == original)
        #expect(store.text("workflow.action.save", fallback: "save") == "Enregistrer")
        #expect(store.selection == "fr-FR")
        #expect(fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey) == preference)
    }

    @Test
    func selectionAndPackSurviveReopenButSuitesRemainIsolated() throws {
        let fixture = try fixture("Reopen")
        defer { fixture.cleanup() }
        let first = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["en"])
        _ = try first.importPack(data: pack(locale: "fr", displayName: "Français", strings: [
            "workflow.action.save": "Enregistrer",
        ]))
        try first.select("fr")

        let reopenedSettings = try #require(UserDefaults(suiteName: fixture.suiteName))
        let reopened = UILanguageStore(settings: reopenedSettings, directory: fixture.directory,
                                       preferredLanguages: ["en"])
        #expect(reopened.selection == "fr")
        #expect(reopened.effectiveLanguageIdentifier == "fr")
        #expect(reopened.text("workflow.action.save", fallback: "save") == "Enregistrer")

        let isolatedName = "D.UILocalization.Isolated.\(UUID().uuidString)"
        let isolatedSettings = try #require(UserDefaults(suiteName: isolatedName))
        defer { isolatedSettings.removePersistentDomain(forName: isolatedName) }
        let isolated = UILanguageStore(settings: isolatedSettings, preferredLanguages: ["en"])
        #expect(isolated.selection == UILanguageStore.systemIdentifier)
        #expect(!isolated.availableLanguages.contains { $0.id == "fr" })
    }

    @Test
    func unicodePercentAndPlaceholderValuesAreInsertedOnce() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        _ = try store.importPack(data: pack(locale: "fr", displayName: "Français", strings: [
            "localization.test.message": "Bienvenue {name} : {count} à 100%",
        ]))
        try store.select("fr")
        let rendered = store.text(
            "localization.test.message",
            fallback: "fallback {name} {count}",
            arguments: ["name": "👩🏽‍🎨 {count}", "count": "7%"]
        )
        #expect(rendered == "Bienvenue 👩🏽‍🎨 {count} : 7% à 100%")
    }

    @Test
    func corruptSavedPackIsReportedAndNotDeleted() throws {
        let fixture = try fixture("Corrupt")
        defer { fixture.cleanup() }
        let damaged = fixture.directory.appendingPathComponent("damaged.json")
        let bytes = Data("{not-json".utf8)
        try bytes.write(to: damaged, options: .withoutOverwriting)

        let store = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["en"])
        #expect(store.effectiveLanguageIdentifier == "en")
        #expect(store.diagnostics.contains { $0.reason == .externalInvalid && $0.name == "damaged.json" })
        #expect(try Data(contentsOf: damaged) == bytes)
    }

    @Test
    func damagedExplicitRegionDoesNotSilentlySelectAnotherRegion() throws {
        let fixture = try fixture("Region")
        defer { fixture.cleanup() }
        let first = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["en"])
        _ = try first.importPack(data: pack(locale: "fr-FR", displayName: "France", strings: [:]))
        _ = try first.importPack(data: pack(locale: "fr-CA", displayName: "Canada", strings: [:]))
        try first.select("fr-fr")
        #expect(first.selection == "fr-FR")
        let broken = fixture.directory.appendingPathComponent("fr-FR.json")
        let original = Data("{broken".utf8)
        try original.write(to: broken)
        let reopened = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                       preferredLanguages: ["en"])
        #expect(reopened.selection == UILanguageStore.systemIdentifier)
        #expect(reopened.effectiveLanguageIdentifier == "en")
        #expect(reopened.availableLanguages.contains { $0.id == reopened.selection })
        #expect(reopened.diagnostics.contains { $0.reason == .savedUnavailable })
        #expect(fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey) == "fr-FR")
        #expect(try Data(contentsOf: broken) == original)
        expectFailure { try reopened.select("fr-FR") }
        #expect(reopened.selection == UILanguageStore.systemIdentifier)
        try reopened.select("fr-CA")
        #expect(reopened.effectiveLanguageIdentifier == "fr-CA")
    }

    @Test
    func boundedNativeReaderRejectsOversizeAndSymlinkThenAcceptsRegularFile() throws {
        let fixture = try fixture("BoundedNative")
        defer { fixture.cleanup() }
        let store = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["en"])
        try store.select("en")
        let originalPreference = fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey)
        let originalLanguages = store.availableLanguages

        let oversized = fixture.directory.appendingPathComponent("oversized-native.json")
        try Data(repeating: 0x20, count: LanguagePackLimits.maximumBytes + 1)
            .write(to: oversized, options: .withoutOverwriting)
        expectFailure { _ = try LanguagePackFileReader.read(from: oversized) }
        #expect(store.selection == "en")
        #expect(store.availableLanguages == originalLanguages)
        #expect(fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey) == originalPreference)

        let valid = fixture.directory.appendingPathComponent("native-input.json")
        let validData = pack(locale: "fr", displayName: "Français", strings: [
            "workflow.action.save": "Enregistrer",
        ])
        try validData.write(to: valid, options: .withoutOverwriting)
        #expect(try LanguagePackFileReader.read(from: valid) == validData)

        let symbolic = fixture.directory.appendingPathComponent("native-link.json")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: valid)
        expectFailure { _ = try LanguagePackFileReader.read(from: symbolic) }
        let fifo = fixture.directory.appendingPathComponent("native-fifo.json")
        try #require(Darwin.mkfifo(fifo.path, 0o600) == 0)
        expectFailure { _ = try LanguagePackFileReader.read(from: fifo) }
        #expect(store.availableLanguages == originalLanguages)

        #expect(try store.importPack(data: LanguagePackFileReader.read(from: valid)) == "fr")
        #expect(store.availableLanguages.contains { $0.id == "fr" })
    }

    @Test
    func oversizedSavedPackIsDiagnosedInPlaceWithoutChangingPreference() throws {
        let fixture = try fixture("OversizedSaved")
        defer { fixture.cleanup() }
        fixture.settings.set("en", forKey: UILanguageStore.selectionDefaultsKey)
        let preference = fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey)
        let oversized = fixture.directory.appendingPathComponent("oversized-saved.json")
        let bytes = Data(repeating: 0x20, count: LanguagePackLimits.maximumBytes + 1)
        try bytes.write(to: oversized, options: .withoutOverwriting)

        let store = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["zh-Hans"])
        #expect(store.selection == "en")
        #expect(store.effectiveLanguageIdentifier == "en")
        #expect(store.diagnostics.contains { $0.reason == .externalInvalid && $0.name == "oversized-saved.json" })
        #expect(fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey) == preference)
        #expect(try Data(contentsOf: oversized) == bytes)
    }

    @Test
    func regularSavedPackLoadsThroughBoundedReader() throws {
        let fixture = try fixture("RegularSaved")
        defer { fixture.cleanup() }
        fixture.settings.set("fr", forKey: UILanguageStore.selectionDefaultsKey)
        let saved = pack(locale: "fr", displayName: "Français", strings: [
            "workflow.action.save": "Enregistrer",
        ])
        try saved.write(to: fixture.directory.appendingPathComponent("fr.json"),
                        options: .withoutOverwriting)

        let store = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["en"])
        #expect(store.selection == "fr")
        #expect(store.text("workflow.action.save", fallback: "save") == "Enregistrer")
        #expect(store.diagnostics.isEmpty)
    }

    @Test
    func reservedSystemLocaleIsRejectedBeforeFileStateOrPreferenceChanges() throws {
        let fixture = try fixture("ReservedSystem")
        defer { fixture.cleanup() }
        let store = UILanguageStore(settings: fixture.settings, directory: fixture.directory,
                                    preferredLanguages: ["en"])
        try store.select("en")
        let preference = fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey)
        let languages = store.availableLanguages
        let reserved = pack(locale: UILanguageStore.systemIdentifier, displayName: "Collision", strings: [
            "workflow.action.save": "Reserved",
        ])

        expectFailure { _ = try store.importPack(data: reserved) }
        #expect(store.selection == "en")
        #expect(store.availableLanguages == languages)
        #expect(store.availableLanguages.filter { $0.id == UILanguageStore.systemIdentifier }.count == 1)
        #expect(fixture.settings.string(forKey: UILanguageStore.selectionDefaultsKey) == preference)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.directory.appendingPathComponent("system.json").path
        ))
    }

    private func expectFailure(_ operation: () throws -> Void) {
        var failed = false
        do { try operation() } catch { failed = true }
        #expect(failed)
    }

    private func pack(
        schemaVersion: Int = 1,
        locale: String,
        displayName: String,
        strings: [String: String]
    ) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": schemaVersion,
            "locale": locale,
            "displayName": displayName,
            "strings": strings,
        ], options: [.sortedKeys])
    }

    private func fixture(_ name: String) throws -> LocalizationFixture {
        let suiteName = "D.UILocalization.\(name).\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        let approvedRoot = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let directory = URL(fileURLWithPath: approvedRoot, isDirectory: true)
            .appendingPathComponent("d-language-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return LocalizationFixture(suiteName: suiteName, settings: settings, directory: directory)
    }
}

private struct LocalizationFixture {
    let suiteName: String
    let settings: UserDefaults
    let directory: URL

    func cleanup() {
        settings.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}


extension UILocalizationTests {
    @Test func containerLibraryActionsResolveFromOfficialLanguageResources() throws {
        let keys = ["container.library.tags", "container.sort.title", "container.sort.source", "container.sort.nameAscending", "container.sort.nameDescending", "container.library.undoCollection", "container.library.redoCollection"]
        for locale in ["zh-Hans", "en"] {
            let language = UILanguageStore(preferredLanguages: [locale]); try language.select(locale)
            for key in keys {
                let text = language.text(key, fallback: "MISSING")
                #expect(text != "MISSING" && text != key && !text.isEmpty)
            }
            #expect(language.text("container.library.undoCollection", fallback: "MISSING") == (locale == "en" ? "Undo Project Asset Library Change" : "撤销保存到项目资产库的变更"))
        }
    }
}

extension UILocalizationTests {
    @Test func recordingCleanupKeepsAllTypedCausesAcrossLanguages() throws {
        let file = DIssue("private file diagnostic", code: "media.audio.recordingFileSyncFailed", arguments: ["code": "28"])
        let directory = DIssue("private directory diagnostic", code: "media.audio.recordingDirectorySyncFailed", arguments: ["code": "5"])
        let combined = try #require(audioIssues([file, directory]))
        let encoded = try JSONEncoder().encode(combined)
        let restored = try JSONDecoder().decode(DIssue.self, from: encoded)
        let language = UILanguageStore(preferredLanguages: ["en"])
        for locale in ["en", "zh-Hans"] {
            try language.select(locale)
            let shown = workflowText(language, try #require(restored.code), arguments: restored.arguments ?? [:])
            #expect(shown.contains("28") && shown.contains("5"))
            #expect(!shown.contains("private") && !shown.contains("{cause}"))
            #expect(shown.contains(locale == "en" ? "recording file" : "录音文件"))
            #expect(shown.contains(locale == "en" ? "recording directory" : "录音目录"))
        }
        #expect(restored.reason == "private file diagnostic；private directory diagnostic")
        #expect(restored.arguments?["cause.code"] == "28")
        #expect(restored.arguments?["additionalCause.code"] == "5")
    }
}

extension UILocalizationTests {
    @Test func libraryAndMusicFailuresKeepTypedReasonsWhenLanguageChanges() throws {
        let language = UILanguageStore(preferredLanguages: ["en"])
        let cases: [(MusicCreationDraft, String, String)] = [
            (.init(), "0.01", "duration"),
            (.init(notes: [.init(pitchText: "C4", startText: "bad", durationText: "1")], hasNoteCondition: true), "2", "noteStart"),
            (.init(notes: [.init(pitchText: "C4", startText: "0", durationText: "0.01")], hasNoteCondition: true), "2", "noteDuration")
        ]
        for (draft, duration, field) in cases {
            do { _ = try draft.makeSequence(durationText: duration); Issue.record("Invalid music field was accepted") }
            catch {
                let issue = try #require(DIssue.presentation(for: error))
                let code = try #require(issue.code)
                #expect(code.hasSuffix("." + field))
                try language.select("zh-Hans")
                let chinese = workflowText(language, code, arguments: issue.arguments ?? [:])
                #expect(!chinese.contains("duration") && !chinese.contains("note") && !chinese.contains("{field}"))
                try language.select("en")
                #expect(workflowText(language, code) != chinese)
            }
        }
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("library-localization-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("metadata.json")
        let bytes = Data("{\"schema\":3,\"metadata\":{},\"unexpected\":true}".utf8)
        try bytes.write(to: file)
        do { _ = try SharedLibraryStore(fileURL: file); Issue.record("Unknown library field was accepted") }
        catch {
            let issue = try #require(DIssue.presentation(for: error))
            #expect(issue.code == "metadata.failure.unknownField")
            #expect(issue.arguments?["fields"] == "unexpected")
            for locale in ["en", "zh-Hans"] {
                try language.select(locale)
                let text = sharedLibraryErrorText(error, language: language)
                #expect(text.contains("unexpected") && !text.contains("{fields}"))
                #expect(text.contains(locale == "en" ? "unknown fields" : "未知字段"))
            }
        }
        #expect(try Data(contentsOf: file) == bytes)
    }
}
