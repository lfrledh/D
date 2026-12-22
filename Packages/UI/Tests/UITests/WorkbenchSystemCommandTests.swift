import AppKit
import DWorkbench
import SwiftUI
import Observation
import Synchronization
import Testing
@testable import UI

@MainActor private final class MenuScopeWindow: NSWindow {
    var active = false
    var modal: NSWindow?
    override var isKeyWindow: Bool { active }
    override var attachedSheet: NSWindow? { modal }
}

@Test func startTextToImageTemplateCompilesWithoutExport() throws {
    let graph = WorkflowExamples.textToImage()
    #expect(graph.nodes.first?.parameters["text"] == .text("雪地里的橘猫"))
    #expect(graph.nodes[1].parameters["count"] == .integer(1))
    let target = try #require(graph.nodes.last)
    let plan = try WorkflowPlanCompiler(registry: .standard).compile(graph, target: target.id)
    for (lhs, rhs) in zip(graph.layout, graph.layout.dropFirst()) {
        let widths = WorkflowCanvasLayoutPolicy.width(lhs.nodeID, in: graph)
            + WorkflowCanvasLayoutPolicy.width(rhs.nodeID, in: graph)
        let gap = rhs.x - lhs.x - Double(widths) / 2
        #expect(gap >= 40)
    }
    #expect(plan.steps.count == 4)
    #expect(!plan.steps.contains { $0.effect == .externalExport })
    #expect(WorkflowRunEndpoint.resolve(nil, ids: graph.nodes.map(\.id), sources: Set(graph.connections.map(\.sourceNode))) == target.id)
}

@MainActor @Test func start03ModelTreeUsesPickerRanksThenNumericTitles() throws {
    let samples = [("B", 3), ("Model 11", 1), ("A", 2), ("Z", 0), ("Model 2", 1)]
    let items = samples.map { title, _ in
        SharedLibraryBrowserEntry(item: SharedLibraryItem(key: title, title: title, kind: .model),
                                  selection: .operation(id: title, modelID: nil))
    }
    let rank = Dictionary(uniqueKeysWithValues: samples)
    let tree = WorkflowOperationTree.buildTree(items, models: true, language: nil) { rank[$0.item.title]! }
    let group = try #require(tree.first?.children)
    #expect(group.compactMap { $0.entry?.item.title } == ["Z", "Model 2", "Model 11", "A", "B"])
}

@Test func startPickerRanksVerifiedBeforeEstimatedAndUnknown() {
    #expect(PickerModelFacts.rank(installed: true, estimate: 128, physical: 16) == 0)
    #expect(PickerModelFacts.rank(installed: false, estimate: 8, physical: 16) == 1)
    #expect(PickerModelFacts.rank(installed: false, estimate: nil, physical: 16) == 2)
    #expect(PickerModelFacts.rank(installed: false, estimate: 128, physical: 16) == 3)
}

@Test func startImageSuggestionMatchesIntentAndPreservesContent() {
    #expect(ChatImageSuggestion.prompt("给我画一只猫") == "一只猫")
    #expect(ChatImageSuggestion.prompt(" 画 ") == nil)
    #expect(ChatImageSuggestion.prompt("帮我画 猫") == nil)
    #expect(ChatImageSuggestion.prompt("请画个桃子") == "个桃子")
    #expect(ChatImageSuggestion.prompt("  PAINT flowers") == nil)
    #expect(ChatImageSuggestion.prompt("Generate an image of snow") == "Generate an image of snow")
    #expect(ChatImageSuggestion.prompt("Tell me about painting") == nil)
}

@MainActor @Test func start03ExportPanelEndsBeforeFeedbackOrRetry() async throws {
    enum Failure: Error { case write }
    var modal = true
    let cancelled: URL? = await QuickExportPresentation.choose(dismiss: { modal = false }) { nil }
    #expect(cancelled == nil && !modal)
    modal = true
    do {
        let _: URL? = try await QuickExportPresentation.choose(dismiss: { modal = false }) { throw Failure.write }
        Issue.record("The export failure must reach the presenter")
    } catch Failure.write { #expect(!modal) }
    modal = true
    let selected = await QuickExportPresentation.choose(dismiss: { modal = false }) { "test.png" }
    #expect(selected == "test.png" && !modal)
}

@Test func start03ImageIntentExamples() {
    #expect(ChatImageSuggestion.prompt("画一只雪地里的橘猫") == "一只雪地里的橘猫")
    #expect(ChatImageSuggestion.prompt("画面比例怎么调") == nil)
    #expect(ChatImageSuggestion.prompt("帮我画张读书会海报") == "张读书会海报")
    #expect(ChatImageSuggestion.prompt("画家梵高的生平") == nil)
    #expect(ChatImageSuggestion.prompt("请画两幅水彩风景") == "两幅水彩风景")
    #expect(ChatImageSuggestion.prompt("画质太差了怎么办") == nil)
    #expect(ChatImageSuggestion.prompt("给我画个小王子") == "个小王子")
    #expect(ChatImageSuggestion.prompt("画一下这个流程") == nil)
    #expect(ChatImageSuggestion.prompt("生成一张小王子的海报") == "生成一张小王子的海报")
    #expect(ChatImageSuggestion.prompt("生成一张表格") == nil)
    #expect(ChatImageSuggestion.prompt("做几张夏日壁纸") == "做几张夏日壁纸")
    #expect(ChatImageSuggestion.prompt("做一张计划表") == nil)
    #expect(ChatImageSuggestion.prompt("生成图片：海边日落") == "生成图片：海边日落")
    #expect(ChatImageSuggestion.prompt("怎么画好人像") == nil)
    #expect(ChatImageSuggestion.prompt("Draw a cat in the snow") == "Draw a cat in the snow")
    #expect(ChatImageSuggestion.prompt("drawing tips for beginners") == nil)
    #expect(ChatImageSuggestion.prompt("paint me a sunset") == "paint me a sunset")
    #expect(ChatImageSuggestion.prompt("draw a conclusion from this data") == nil)
    #expect(ChatImageSuggestion.prompt("Generate an image of a lighthouse") == "Generate an image of a lighthouse")
    #expect(ChatImageSuggestion.prompt("paint colors for a bedroom") == nil)
    #expect(ChatImageSuggestion.prompt("  请帮我画一座山  ") == "一座山")
    #expect(ChatImageSuggestion.prompt("DRAW A LINE.") == nil)
    #expect(ChatImageSuggestion.prompt("  pAinT An Orchid ") == "pAinT An Orchid")
}

@Test func startWorkflowRunEndpoints() {
    let a = UUID(), b = UUID(), c = UUID()
    #expect(WorkflowRunEndpoint.resolve(nil, ids: [], sources: []) == nil)
    #expect(WorkflowRunEndpoint.resolve(nil, ids: [a,b,c], sources: [a]) == nil)
    #expect(WorkflowRunEndpoint.resolve(nil, ids: [a,b,c], sources: [a,b]) == c)
    #expect(WorkflowRunEndpoint.resolve(a, ids: [a,b,c], sources: [a,b]) == a)
    #expect(WorkflowRunEndpoint.resolve(c, ids: [a,b], sources: [a]) == b)
}

@Suite(.serialized) @MainActor struct WorkbenchSystemCommandTests {
    @Test func continuationUsesOneEditAndNeverFallsBackOnSaveOrCancellation() async throws {
        var edits = 0, assets: [QuickCanvasResult] = []
        let id = UUID()
        func insert(_ cause: (any Error)?) async throws -> QuickCanvasResult {
            try await QuickCanvasResult.insert(create: {
                if let cause { throw cause }
                edits += 1; return id
            }, insertAsset: { assets.append($0) })
        }
        #expect(try await insert(nil) == .recipe(id))
        #expect(try await insert(QuickRecipeFailure.installationChanged) == .modelChanged)
        #expect(try await insert(QuickRecipeFailure.incompleteParameters) == .asset)
        await #expect(throws: QuickRecipeFailure.targetChanged) { try await insert(QuickRecipeFailure.targetChanged) }
        await #expect(throws: CancellationError.self) { try await insert(CancellationError()) }
        await #expect(throws: CocoaError.self) { try await insert(CocoaError(.fileWriteNoPermission)) }
        #expect(edits == 1 && assets == [.modelChanged, .asset])
    }

    @Test func retiringCommandBridgeCannotUnbindItsSameWindowReplacement() {
        let window = MenuScopeWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.active = true
        let root = NSView(frame: .init(x: 0, y: 0, width: 600, height: 400))
        window.contentView = root
        defer { window.close() }
        let scope = WorkbenchCommandScope()
        let old = WorkbenchCommandWindow.View(scope: scope)
        root.addSubview(old)
        let replacement = WorkbenchCommandWindow.View(scope: scope)
        root.addSubview(replacement)
        #expect(scope.window === window && scope.sourceView === replacement)
        WorkbenchCommandWindow.dismantleNSView(old, coordinator: ())
        #expect(scope.window === window && scope.sourceView === replacement)
        old.removeFromSuperview()
        #expect(scope.window === window && scope.sourceView === replacement)
        #expect(scope.permitsVisibleCommands)
        replacement.removeFromSuperview()
        #expect(scope.window == nil && scope.sourceView == nil)
    }

    @Test func visibleOwnerCommandResumesOnlyAfterAllChildGatesClose() throws {
        let window = MenuScopeWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 680),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.active = true
        let host = NSHostingView(rootView: Text("Controlled owner"))
        window.contentView = host
        let scope = WorkbenchCommandScope(); scope.window = window; scope.sourceView = host
        defer { window.close() }
        #expect(scope.permitsVisibleCommands)
        let opened = Mutex(false)
        withObservationTracking { _ = scope.permitsVisibleCommands } onChange: { opened.withLock { $0 = true } }
        let preferences = ChatDisplayPreferencesState()
        let parent = try #require(WorkbenchChildPanelHandle(owner: window, title: "Parent",
            content: AnyView(Text("Controlled panel")), preferences: preferences, language: nil))
        defer { parent.close() }
        #expect(opened.withLock { $0 })
        #expect(!scope.permitsVisibleCommands)
        let child = try #require(WorkbenchChildPanelHandle(owner: window, title: "Nested",
            content: AnyView(Text("Controlled nested panel")), preferences: preferences, language: nil))
        let nestedClosed = Mutex(false)
        withObservationTracking { _ = scope.permitsVisibleCommands } onChange: { nestedClosed.withLock { $0 = true } }
        child.close()
        #expect(nestedClosed.withLock { $0 })
        #expect(!scope.permitsVisibleCommands)
        let parentClosed = Mutex(false)
        withObservationTracking { _ = scope.permitsVisibleCommands } onChange: { parentClosed.withLock { $0 = true } }
        parent.close()
        #expect(parentClosed.withLock { $0 })
        // No canvas click or canvas command publication is needed to save the
        // current owner. A retained but hidden owner must remain ineligible.
        #expect(scope.permitsVisibleCommands)
        host.isHidden = true; #expect(!scope.permitsVisibleCommands)
        host.isHidden = false; #expect(scope.permitsVisibleCommands)
        window.active = false; #expect(!scope.permitsVisibleCommands)
    }

    @Test func exactWindowScopeRejectsOtherWindowSheetAndDestroyedHost() {
        let main = MenuScopeWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let viewer = MenuScopeWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        main.isReleasedWhenClosed = false; viewer.isReleasedWhenClosed = false
        defer { main.modal = nil; main.close(); viewer.close() }
        let scope = WorkbenchCommandScope(); #expect(!scope.permitsCommands)
        scope.window = main; main.active = true; #expect(scope.permitsCommands)
        main.active = false; viewer.active = true; #expect(!scope.permitsCommands)
        main.active = true; main.modal = viewer; #expect(!scope.permitsCommands)
        main.modal = nil; #expect(scope.permitsCommands)
        scope.window = nil; #expect(!scope.permitsCommands)
    }

    @Test func exportRetainsCapturedStoreAndRejectsChangedSelectionBeforeWriting() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]!).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("A.dproject"), name: "A")
        let other = try await ProjectStore.create(at: root.appendingPathComponent("B.dproject"), name: "B")
        let source = root.appendingPathComponent("Source.txt"); try Data("Original".utf8).write(to: source)
        let published = try await store.importWorkflowMediaFile(at: source)
        let destination = root.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var active = store
        let command = WorkbenchAssetExportCommand(store: store, reference: published.record.reference, staleMessage: "target changed", isCurrent: { active === store })
        let before = await store.snapshot(), otherBefore = await other.snapshot()
        do {
            _ = try await command.perform { active = other; return destination }
            Issue.record("A destination-panel suspension must not redirect to a new project")
        } catch { #expect(error.localizedDescription.contains("target changed")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        active = store
        #expect(try await command.perform { nil } == false)
        let file = destination.appendingPathComponent("Result.txt")
        #expect(try await command.perform { file })
        #expect(try Data(contentsOf: file) == Data("Original".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).count == 1)
        do {
            _ = try await command.perform { file }
            Issue.record("An existing export must never be replaced")
        } catch {
            #expect(WorkflowIssue.presentation(for: error)?.code == "project.failure.alreadyExists")
        }
        #expect(try Data(contentsOf: file) == Data("Original".utf8))
        let next = QuickStartPresentation.numberedCopy(file.lastPathComponent, number: 2)
        #expect(next == "Result (2).txt")
        #expect(try await command.perform { nil } == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).count == 1)
        #expect(try await command.perform { destination.appendingPathComponent(next) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).count == 2)
        #expect(await store.snapshot() == before)
        #expect(await other.snapshot() == otherBefore)
        #expect(try Data(contentsOf: source) == Data("Original".utf8))
        try await store.close(); try await other.close()
    }

    @Test func promptAndExportRules() {
        typealias S = QuickStartPresentation
        #expect(S.hideMissingPrompt("workflow.input.promptRequired", attempted: false))
        #expect(!S.hideMissingPrompt("workflow.input.promptRequired", attempted: true))
        #expect(!S.hideMissingPrompt("quick.failure.portInput", attempted: false))
        #expect(S.filename(prompt: "雪/地:里\n的橘猫", fallback: "D", suffix: "png") == "雪地里的橘猫.png")
        #expect(S.filename(prompt: " /..:", fallback: "D Image", suffix: "jpg") == "D Image.jpg")
        for mark in "，。,.；;" {
            #expect(S.filename(prompt: "Poster\(mark) night", fallback: "D", suffix: "png") == "Poster.png")
        }
        let long = String(repeating: "🐈", count: 32)
        #expect(S.filename(prompt: long, fallback: "D", suffix: "png") == String(long.prefix(24)) + ".png")
        typealias C = NativeTextEditor.Coordinator
        #expect(C.shouldSubmit(markedText: false, sendsOnReturn: true, alwaysSubmitCommandReturn: true, modifiers: .command))
        #expect(!C.shouldSubmit(markedText: true, sendsOnReturn: true, alwaysSubmitCommandReturn: true, modifiers: .command))
    }

    @Test func recoveryKeepsStagesAndRunsDistinctAndNeverChoosesAMixedQueue() {
        let first = UUID(), second = UUID()
        let stageOnly = WorkflowDockRecovery.targets(stageIDs: [first], runIDs: [])
        #expect(stageOnly == [.stage(first)])
        #expect(WorkflowDockRecovery.targets(stageIDs: [first], runIDs: [second]).count == 2)
        #expect(WorkflowDockRecovery.targets(stageIDs: [first], runIDs: [first]).count == 2)
        #expect(stageOnly != WorkflowDockRecovery.targets(stageIDs: [second], runIDs: []))
        #expect(WorkflowDockRecovery.targets(stageIDs: [], runIDs: [first]) == [.run(first)])
        #expect(WorkflowMediaFormat.supportsReadOnlyExport("text/plain"))
        #expect(!WorkflowMediaFormat.supportsReadOnlyExport("application/unknown"))
    }

    @Test func menuResourcesAreRealBilingualSentences() throws {
        let keys = ["recent", "recentEmpty", "import", "export", "showLeft", "hideLeft", "showRight", "hideRight", "actualSize", "fit", "showWorkbench", "run", "generate", "runSettings", "pause", "resume", "stop", "retrySave", "blankFlow", "templates", "stale", "guide"]
        for locale in ["zh-Hans", "en"] {
            let language = UILanguageStore(preferredLanguages: [locale]); try language.select(locale)
            // The real Commands use CommonText for Zoom In, Zoom Out and Workflow.
            let common: [CommonText] = [.zoomInCanvas, .zoomOutCanvas, .workflow]
            let labels = keys.map { ($0, systemMenuText(language, $0)) }
                + common.map { ($0.rawValue, $0.text(language)) }
            for (key, value) in labels {
                #expect(!value.isEmpty && value != "—" && value != key && !value.contains("systemMenu."))
            }
        }
    }
}
