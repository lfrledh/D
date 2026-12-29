import Foundation
import Testing
import DWorkbench
@testable import UI

@Suite @MainActor struct ModelAcquisitionTests {
    @Test func componentLicenseNamesIncludeModelDependenciesWithoutDuplicates() throws {
        let entry = try #require(try ModelCatalog.entries().first { $0.id == "ace-step-1.5-xl-sft-f32-no-lm" })
        #expect(ModelLicenseInformation.licenseNames(for: entry) == ["MIT", "Apache-2.0"])
    }

    @Test func declarationTitlesAndStoredGroupPositions() throws {
        let entries = try ModelCatalog.entries()
        let languages = ["en", "zh-Hans"].map { UILanguageStore(preferredLanguages: [$0]) }
        for entry in entries {
            if let model = ModelAcquisitionInformation.descriptor(entry) {
                #expect(ModelNodeUILocalization.caption(entry.displayTitle, precision: model.precision) == entry.displayTitle)
                for language in languages {
                    #expect(ModelNodeUILocalization.title(model, language: language) == entry.displayTitle, "model \(entry.id)")
                }
            }
        }
        #expect(ModelNodeCatalog.restoredFamilyPath("models/mode:video/family:h3.c") == "models/mode:video/family:MiniMax H3")
        #expect(ModelNodeCatalog.restoredFamilyPath("models/mode:video/family:ltx-2-mlx") == "models/mode:video/family:LTX 2.3")
        #expect(ModelNodeCatalog.restoredFamilyPath("custom/h3.c") == "custom/h3.c")
        #expect(ModelNodeUILocalization.caption("Example · 8-bit", precision: "8-bit") == "Example · 8-bit")
        for locale in ["en", "zh-Hans"] {
            let language = UILanguageStore(preferredLanguages: [locale])
            let checking = SidebarModelStatus.label(checking: true, identity: "unavailable", preferred: nil, inventory: nil, language: language)
            #expect(checking == (locale == "en" ? "Checking" : "正在检查"))
            #expect(SidebarModelStatus.label(checking: false, identity: "unavailable", preferred: nil, inventory: nil, language: language) == nil)
        }
    }

    @Test func allModelTitlesResolveForCardsAndAccessibility() {
        for locale in ["en", "zh-Hans"] {
            let language = UILanguageStore(preferredLanguages: [locale])
            for descriptor in ModelNodeCatalog.entries {
                let title = ModelNodeUILocalization.title(descriptor, language: language)
                #expect(!title.isEmpty && title != "—" && !title.hasPrefix("modelNode."))
                #expect(title == ModelNodeUILocalization.display(descriptor, language: language).title)
            }
        }
    }

    private static let firstGeneration: Set<String> = [
        "ace-step-1.5-xl-sft-f32-no-lm",
        "flux2-dev-bf16",
        "flux2-klein-4b-bf16",
        "flux2-klein-4b-q8",
        "ltx-2.5-bf16",
        "minimax-h3-fl2va-bf16",
        "mrt2-small-export-v1",
        "qwen25-0.5b-q4",
        "qwen25-1.5b-q4",
        "qwen25-32b-q4",
        "qwen25-7b-q4",
        "qwen35-9b-bf16",
        "qwen35-9b-q4",
        "qwen38-27b-bf16",
        "qwen38-27b-q4",
        "stable-audio-small-music",
        "swift-f0-0.1.2-cpu-v1",
        "wan21-t2v-1.3b-bf16",
    ]
    @Test func allFrozenDisclosuresHaveSeparatedFactsAndLocalizedSources() throws {
        let entries = try ModelCatalog.entries()
        let zh = UILanguageStore(preferredLanguages: ["zh-Hans"]), en = UILanguageStore(preferredLanguages: ["en"])
        #expect(entries.filter(\.localPreparedOnly).count == 2)
        for entry in entries {
            if !entry.localPreparedOnly {
                let memoryKey = "modelManagement.catalog." + entry.id + ".memory"
                #expect(en.text(memoryKey, fallback: "MISSING") != "MISSING")
                #expect(zh.text(memoryKey, fallback: "MISSING") != "MISSING")
            }
            let disclosure = try #require(entry.acquisitionDisclosure)
            #expect(disclosure.version == 2)
            let calendar = DateFormatter()
            calendar.locale = Locale(identifier: "en_US_POSIX")
            calendar.timeZone = TimeZone(secondsFromGMT: 0)
            calendar.dateFormat = "yyyy-MM-dd"
            calendar.isLenient = false
            let date = try #require(calendar.date(from: disclosure.checkedAt))
            #expect(calendar.string(from: date) == disclosure.checkedAt)
            if Self.firstGeneration.contains(entry.id) { #expect(disclosure.checkedAt == "2026-10-26") }
            #expect(!disclosure.components.isEmpty)
            for key in ["modelAcquisition.responsibility", "start.picker.license", "modelAcquisition.noLicense"] {
                #expect(zh.text(key, fallback: "MISSING") != "MISSING")
                #expect(en.text(key, fallback: "MISSING") != "MISSING")
            }
            for source in disclosure.components.flatMap(\.sources) {
                #expect(source.url.scheme == "https")
                #expect(source.sha256 == nil || source.sha256?.count == 64)
            }
        }
        let q8 = try #require(entries.first { $0.id == ModelCatalog.flux2ID }?.acquisitionDisclosure)
        #expect(q8.components.first?.license == nil && q8.access == .publicRepository)
        let pitch = try #require(entries.first { $0.id == "swift-f0-0.1.2-cpu-v1" }?.acquisitionDisclosure)
        #expect(pitch.components.first(where: { $0.id == "weights" })?.license == nil && pitch.access == .publicRepository)
        for entry in entries where entry.acquisitionDisclosure?.components.contains(where: { $0.sources.isEmpty }) == true {
            let sources = ModelLicenseInformation.sourcePages(for: entry)
            #expect(sources.contains { $0.path == "/" + entry.repository + "/tree/" + entry.revision })
            #expect(sources.allSatisfy { $0.scheme == "https" && $0.user == nil && $0.query == nil })
        }
        let gated = try #require(entries.first { $0.id == "flux2-dev-bf16" }?.acquisitionDisclosure)
        #expect(gated.access == .sourceWebsiteApproval && gated.components.first?.license == "FLUX Non-Commercial License v2")
    }

    @Test func acquisitionAndCardPurposeUsesCanonicalOperationTranslation() throws {
        let entry = try #require(ModelCatalog.entries().first { $0.id == "qwen35-9b-q4" })
        let source = try #require(ModelAcquisitionInformation.descriptor(entry))
        let en = UILanguageStore(preferredLanguages: ["en"])
        let zh = UILanguageStore(preferredLanguages: ["zh-Hans"])
        let localized = ModelNodeUILocalization.display(source, language: en)
        #expect(localized.summary == en.text("workflow.operation.d.model.qwen35-9b.detail", fallback: "MISSING"))
        #expect(localized.summary != source.summary)
        // Approved wording in D-UI-TEXT-04-rewrite.tsv, line 468.
        #expect(ModelNodeUILocalization.display(source, language: zh).summary ==
            zh.text("workflow.operation.d.model.qwen35-9b.detail", fallback: "MISSING"))
        #expect(localized.id == source.id && localized.modelIdentity == source.modelIdentity && localized.revision == source.revision)
        #expect(ModelAcquisitionInformation.descriptor(entry) == source)
    }

    @Test func registeredVideoSpecificationsUseExactRoutesWithoutGuessingCounts() throws {
        let entries = try ModelCatalog.entries()
        let h3 = try #require(entries.first { $0.workflowProfileID == "d.video.minimax-h3-fl2va-bf16-full-v1" })
        let source = try #require(ModelAcquisitionInformation.descriptor(h3))
        #expect(source.parameterScale?.publishedBillions == "33")
        #expect(source.parameterScale?.scope == .transformer && source.weightSummary == "BF16")
        #expect(source.parameterScale?.sourceURLs.isEmpty == false)
        let q8 = try #require(entries.first { $0.id == "local-ltx-2.3-dev-q8-gemma3-q4-test-v1" })
        #expect(ModelAcquisitionInformation.descriptor(q8)?.weightSummary == "model.spec.weight.ltxMixed")
        let ltx25 = try #require(entries.first { $0.workflowProfileID == "d.video.ltx-2.5-dev-bf16-full-v1" })
        let pitch = try #require(entries.first(where: ModelCatalog.isPitch))
        let spec = try #require(ModelAcquisitionInformation.descriptor(pitch))
        #expect("pitch:" + spec.revision == pitch.workflowIdentity)
        let unknown = ModelCatalogEntry(id: pitch.id, title: pitch.title, repository: pitch.repository,
            revision: "unrecorded", files: pitch.files, workflowProfileID: pitch.workflowProfileID,
            workflowIdentity: pitch.workflowIdentity)
        #expect(ModelAcquisitionInformation.descriptor(unknown) == nil)
        let ltx = try #require(ModelAcquisitionInformation.descriptor(ltx25))
        #expect(ltx.parameterScale == nil && ltx.weightSummary == "BF16")
        for (revision, operation, identity) in [
            ("unrecorded-version", h3.workflowProfileID, h3.workflowIdentity),
            (h3.revision, h3.workflowProfileID, "unknown-model"),
            (h3.revision, "d.model.language", h3.workflowIdentity)
        ] {
            let changed = ModelCatalogEntry(id: h3.id, title: h3.title, repository: h3.repository,
                revision: revision, files: h3.files, workflowProfileID: operation, workflowIdentity: identity)
            #expect(ModelAcquisitionInformation.descriptor(changed) == nil)
        }
        for entry in entries {
            // Before sibling profiles existed a repo/revision pair was unique.
            // New siblings at the same revision must bind their own descriptor.
            let siblings = entries.filter { $0.repository == entry.repository && $0.revision == entry.revision }
            if siblings.count > 1, let operation = entry.workflowProfileID, let identity = entry.workflowIdentity {
                let card = try #require(ModelAcquisitionInformation.descriptor(entry))
                #expect(card.id == entry.id)
                #expect(card.revision == entry.revision)
                #expect(card.operations.contains { $0.id == operation })
                #expect(siblings.filter { $0.workflowIdentity == identity }.count == 1)
                continue
            }
            let previous = ModelNodeCatalog.entries.first {
                $0.revision == entry.revision && ($0.id == entry.workflowIdentity || $0.modelIdentity == entry.repository
                    || (entry.id == "stable-audio-small-music" && $0.id == "sm-music"))
            }
            if let previous { #expect(ModelAcquisitionInformation.descriptor(entry) == previous) }
        }
    }

    @Test func exactModelFunctionsDoNotCrossFamiliesOrDuplicateMetadata() throws {
        let entries = SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: nil)
        let legacy = try #require(entries.first { SharedModelLibraryCard.functions($0).contains { $0.id == "d.text.rewrite" } })
        let modern = try #require(entries.first { if case .operation(WorkflowModelRoutes.qwen35, _) = $0.selection { true } else { false } })
        #expect(SharedModelLibraryCard.functions(legacy).count == 2)
        #expect(!SharedModelLibraryCard.functions(modern).contains { $0.id == "d.text.rewrite" })
        let rewrite = try #require(SharedModelLibraryCard.resolve(legacy, function: "d.text.rewrite", current: entries))
        #expect(rewrite.id == legacy.id && rewrite.item.key == legacy.item.key && rewrite.item == legacy.item)
        #expect(SharedLibraryBrowserLogic.canvasTransfer(for: rewrite) != SharedLibraryBrowserLogic.canvasTransfer(for: legacy))
        #expect(SharedModelLibraryCard.resolve(modern, function: "d.text.rewrite", current: entries) == nil)
        #expect(SharedModelLibraryCard.resolve(legacy, function: "d.text.rewrite", current: [modern]) == nil)
        let store = try SharedLibraryStore(), enriched = SharedModelLibraryCard.searchEntry(legacy, language: nil)
        let title = try #require(SharedModelLibraryCard.functions(legacy).first { $0.id == "d.text.rewrite" })
        var query = SharedLibraryQuery(); query.text = WorkflowCanvasPresentation.operationTitle(title, language: nil)
        let found = try SharedLibraryBrowserLogic.visibleEntries([enriched], store: store, query: query, scope: .all)
        #expect(found.map(\.id) == [legacy.id])
        let unavailable = entries.filter { if case .unavailable = $0.selection { true } else { false } }
        #expect(unavailable.allSatisfy { SharedModelLibraryCard.functions($0).isEmpty })
    }
    @Test func modelNavigationAndGroupingHaveBoundedOwnership() throws {
        let state = SharedLibraryBrowserState()
        state.operationPath = ["models/mode:text", "models/mode:text/family:Qwen2.5"]
        state.migrateModelPath()
        #expect(state.modelModality == .text && state.navigationScrolls[state.modelScrollKey] != nil)
        let key = state.modelScrollKey
        state.modelModality = .image
        #expect(state.modelScrollKey != key)
        state.migrateModelPath(); #expect(state.modelModality == .image)
        let entries = SharedLibraryProjection.entries(models: [], readiness: [:], tools: [], projects: [], language: nil).filter { $0.item.kind == .model }
        let cache = state.modelGroupsCache, first = cache.tree(entries, language: nil)
        #expect(first.contains { $0.id.hasSuffix("/mode:text") } && first.contains { $0.id.hasSuffix("/mode:image") })
        _ = cache.tree(entries, language: nil); #expect(cache.builds == 1)
        _ = cache.tree(Array(entries.dropFirst()), language: nil); #expect(cache.builds == 2)
    }

}
