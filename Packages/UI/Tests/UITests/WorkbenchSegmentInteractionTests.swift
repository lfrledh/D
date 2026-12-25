import AppKit
import DWorkbench
import DInference
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import UI

/// Host the production representable with an independently observable binding.
@MainActor final class NativeTabFixture {
    final class Window: NSWindow {
        var admitted = true
        override var isKeyWindow: Bool { admitted }
    }

    @MainActor final class Selection {
        var value = 0
        var accepts = true
        var requests: [Int] = []
        var binding: Binding<Int> {
            Binding(get: { self.value }, set: {
                self.requests.append($0)
                if self.accepts { self.value = $0 }
            })
        }
    }

    @MainActor struct Content {
        var selection = Selection()
        var choices = [(0, "A"), (1, "B"), (2, "C"), (3, "D")]
        var owner = 1
        var enabled = true
        var visible = true
        var unavailable: Set<Int> = []
        var compact = false
        var thickness: CGFloat = 32
        var preferences = ChatDisplayPreferences()
        var scheme: ColorScheme = .light
        var panel: WorkbenchChildCloseGate?

        var view: some View {
            WorkbenchGlassSegments(title: "Categories", selection: selection.binding, choices: choices,
                identifiers: choices.map { "item-\($0.0)" }, owner: AnyHashable(owner),
                standard: true, trackThickness: thickness, compactNavigation: compact, unavailable: unavailable)
                .disabled(!enabled)
                .environment(\.workbenchContentVisible, visible)
                .environment(\.workbenchChildClose, panel)
                .environment(\.chatDisplayPreferences, preferences)
                .environment(\.colorScheme, scheme)
        }
    }

    let window: Window
    let host: NSHostingView<AnyView>
    var content: Content

    init(width: CGFloat = 264, content: Content = Content()) {
        self.content = content
        host = NSHostingView(rootView: AnyView(content.view))
        host.sizingOptions = []
        host.frame = CGRect(x: 0, y: 0, width: width, height: 64)
        window = Window(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    func tabs() throws -> WorkbenchNativeTabs {
        host.layoutSubtreeIfNeeded()
        let controls = Self.controls(in: host)
        try #require(controls.count == 1)
        return try #require(controls.first)
    }

    @discardableResult func update() throws -> WorkbenchNativeTabs {
        // A fresh binding reads the owner's value even after a rejected write.
        host.rootView = AnyView(content.view)
        return try tabs()
    }

    fileprivate static func controls(in root: NSView) -> [WorkbenchNativeTabs] {
        if let tabs = root as? WorkbenchNativeTabs { return [tabs] }
        return root.subviews.flatMap { controls(in: $0) }
    }

    static func categories(in root: NSView) throws -> WorkbenchNativeTabs {
        let labels = QuickCategory.allCases.map { workflowText(nil, "quick.category.\($0.rawValue)", fallback: $0.rawValue) }
        let matches = controls(in: root).filter { tabs in
            tabs.segmentCount == labels.count && labels.indices.allSatisfy { tabs.label(forSegment: $0) == labels[$0] }
        }
        try #require(matches.count == 1)
        return try #require(matches.first)
    }
}

@MainActor extension WorkbenchNativeTabs {
    /// Exercise window-local drag events and transient native values separately
    /// from target/action. Never enter AppKit's blocking mouseDown tracking loop.
    private func tabEvent(_ type: NSEvent.EventType, at position: CGFloat) throws -> NSEvent {
        let owner = try #require(window)
        try #require(segmentCount > 0)
        let point = CGPoint(x: (position + 0.5) * bounds.width / CGFloat(segmentCount), y: bounds.midY)
        return try #require(NSEvent.mouseEvent(with: type, location: convert(point, to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: owner.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
    }

    func releaseSample(at position: CGFloat) throws {
        mouseUp(with: try tabEvent(.leftMouseUp, at: position))
    }

    func dragSample(at position: CGFloat) throws {
        mouseDragged(with: try tabEvent(.leftMouseDragged, at: position))
        let index = Int(position.rounded())
        if (0..<segmentCount).contains(index), isEnabled(forSegment: index) { selectedSegment = index }
    }

    func sendTabAction(_ index: Int) throws {
        try #require((0..<segmentCount).contains(index))
        selectedSegment = index
        try sendCurrentTabAction()
    }

    func sendCurrentTabAction() throws {
        let index = selectedSegment
        let selector = try #require(action)
        let recipient = try #require(target)
        let delivered = sendAction(selector, to: recipient)
        if isEnabled, (0..<segmentCount).contains(index), isEnabled(forSegment: index) {
            #expect(delivered)
        }
    }
}

@Suite @MainActor struct WorkbenchSegmentInteractionTests {
    @Test(arguments: [1, 2, 4, 7], [CGFloat(32), 44])
    func nativeSegmentsKeepFirstLayoutAndSingleSelection(count: Int, thickness: CGFloat) throws {
        let width = CGFloat(count) * 66
        let fixture = NativeTabFixture(width: width, content: .init(
            choices: (0..<count).map { ($0, String($0)) }, thickness: thickness))
        defer { fixture.close() }
        let tabs = try fixture.tabs()
        let initial = tabs.convert(tabs.bounds, to: fixture.host)
        #expect(initial.width == width && initial.height > 0)
        #expect(fixture.host.bounds.contains(initial))
        #expect(tabs.segmentCount == count && tabs.trackingMode == .selectOne)
        #expect(tabs.borderShape == .capsule)
        if #available(macOS 27.0, *) { #expect(tabs.role == .tabs) }
        for index in 0..<count {
            fixture.content.selection.value = index
            let updated = try fixture.update()
            #expect(updated === tabs)
            #expect(updated.convert(updated.bounds, to: fixture.host) == initial)
            #expect(updated.selectedSegment == index)
            #expect((0..<count).filter { updated.isSelected(forSegment: $0) } == [index])
        }
        #expect(fixture.content.selection.requests.isEmpty)
    }

    @Test func noAvailableDestinationDoesNotInventASelection() throws {
        let fixture = NativeTabFixture(content: .init(unavailable: [0, 1, 2, 3]))
        defer { fixture.close() }
        let selection = fixture.content.selection
        let tabs = try fixture.tabs()
        try #require(tabs.segmentCount == 4)
        for index in 0..<tabs.segmentCount {
            #expect(!tabs.isEnabled || !tabs.isEnabled(forSegment: index))
            try tabs.sendTabAction(index)
        }
        fixture.content.choices = []
        fixture.host.rootView = AnyView(fixture.content.view)
        fixture.host.layoutSubtreeIfNeeded()
        #expect(NativeTabFixture.controls(in: fixture.host).allSatisfy { $0.segmentCount == 0 })
        #expect(selection.value == 0 && selection.requests.isEmpty)
        fixture.content.choices = [(2, "C"), (0, "A")]
        fixture.content.unavailable = []
        let restored = try fixture.update()
        #expect(restored.selectedSegment == 1 && selection.requests.isEmpty)
        try restored.sendTabAction(0)
        #expect(selection.requests == [2])
    }

    @Test func releaseOnlyAndContextCancellation() throws {
        let fixture = NativeTabFixture()
        defer { fixture.close() }
        let selection = fixture.content.selection
        let tabs = try fixture.tabs()
        #expect(!tabs.isContinuous && !tabs.mouseDownCanMoveWindow)
        // Read and restore the actual AppKit action mask.
        let mask = NSEvent.EventTypeMask(rawValue: .init(truncatingIfNeeded: tabs.sendAction(on: .leftMouseUp)))
        _ = tabs.sendAction(on: mask)
        #expect(mask.contains(.leftMouseUp))
        #expect(mask.intersection([.leftMouseDown, .leftMouseDragged]).isEmpty)
        for position: CGFloat in [1, 2, 3, 0, -2, 5, 3] {
            try tabs.dragSample(at: position)
            #expect(selection.value == 0 && selection.requests.isEmpty)
        }
        selection.accepts = false
        try tabs.sendCurrentTabAction()
        #expect(selection.requests == [3] && selection.value == 0)
        #expect(try fixture.update().selectedSegment == 0)
        selection.accepts = true
        try tabs.sendTabAction(2)
        try fixture.update()
        try tabs.sendTabAction(2)
        #expect(selection.value == 2 && selection.requests == [3, 2])

        try tabs.dragSample(at: 0)
        fixture.window.setContentSize(CGSize(width: 320, height: 64))
        let resized = try fixture.update()
        try resized.releaseSample(at: 0)
        #expect(resized.bounds.width == 320 && resized.selectedSegment == 2)
        #expect(selection.requests == [3, 2])

        // Replace the owner and option order with a native value still pending.
        try resized.dragSample(at: 3)
        fixture.content.owner += 1
        fixture.content.selection = .init()
        fixture.content.choices = [(3, "D"), (0, "A"), (2, "C")]
        let replacement = try fixture.update()
        let current = fixture.content.selection
        try #require(replacement.segmentCount == 3 && replacement.selectedSegment == 1)
        try replacement.releaseSample(at: 2)
        #expect(current.requests.isEmpty && current.value == 0)
        try replacement.sendTabAction(0)
        #expect(current.requests == [3] && current.value == 3)
        #expect(selection.requests == [3, 2] && selection.value == 2)
    }

    @Test func outsideHiddenAndResignedReleasesDoNotChangeOwner() throws {
        let fixture = NativeTabFixture()
        defer { fixture.close() }
        let selection = fixture.content.selection
        for endpoint: CGFloat in [-2, 5] {
            let tabs = try fixture.update()
            try tabs.dragSample(at: 2)
            try tabs.releaseSample(at: endpoint)
            #expect(selection.value == 0 && selection.requests.isEmpty)
        }
        let tabs = try fixture.update()
        try tabs.dragSample(at: 2)
        fixture.host.isHidden = true
        try tabs.releaseSample(at: 2)
        #expect(selection.requests.isEmpty)
        fixture.host.isHidden = false
        try fixture.update()
        try tabs.dragSample(at: 3)
        fixture.window.admitted = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: fixture.window)
        try tabs.releaseSample(at: 3)
        #expect(selection.requests.isEmpty)
        fixture.window.admitted = true
        let restored = try fixture.update()
        #expect(restored.selectedSegment == 0)
        try restored.sendTabAction(1)
        #expect(selection.requests == [1] && selection.value == 1)
    }

    @Test func compactTrackingExcludesUnavailableDisabledAndHiddenChoices() throws {
        let fixture = NativeTabFixture(width: WorkbenchDesign.Shell.navContextWidth,
            content: .init(unavailable: [1], compact: true, thickness: WorkbenchDesign.Height.control))
        defer { fixture.close() }
        let selection = fixture.content.selection
        let tabs = try fixture.tabs()
        #expect(tabs.isEnabled && !tabs.isEnabled(forSegment: 1))
        try tabs.sendTabAction(1)
        #expect(selection.requests.isEmpty)
        for visible in [true, false] {
            fixture.content.enabled = !visible
            fixture.content.visible = visible
            let inactive = try fixture.update()
            #expect(!inactive.isEnabled)
            try inactive.sendTabAction(2)
            #expect(selection.requests.isEmpty && selection.value == 0)
        }
        fixture.content.visible = true
        let active = try fixture.update()
        try #require(active.isEnabled && active.selectedSegment == 0)
        try active.sendTabAction(2)
        #expect(selection.requests == [2] && selection.value == 2)
    }

    @Test func keyboardArrowsSkipUnavailableChoicesInBothDirections() throws {
        let fixture = NativeTabFixture(content: .init(unavailable: [1, 3]))
        defer { fixture.close() }
        let tabs = try fixture.tabs()
        try #require(fixture.window.makeFirstResponder(tabs))
        for right in [true, false] {
            let key = right ? "\u{F703}" : "\u{F702}"
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: right ? 124 : 123))
            fixture.window.sendEvent(event)
            try fixture.update()
            #expect(fixture.window.firstResponder === tabs)
            #expect(tabs.selectedSegment == (right ? 2 : 0))
        }
        #expect(fixture.content.selection.requests == [2, 0])
    }

    @Test func importCommandRejectsChangedTargetAndKeepsCancellationSideEffectFree() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("A.dproject"), name: "A")
        let other = try await ProjectStore.create(at: root.appendingPathComponent("B.dproject"), name: "B")
        let source = root.appendingPathComponent("Source.txt"); try Data("Original".utf8).write(to: source)
        let before = await store.snapshot(), otherBefore = await other.snapshot()
        var active: ProjectStore = store
        var refreshes = 0
        let command = WorkbenchAssetImportCommand(store: store, controller: nil, staleMessage: "target changed", isCurrent: { active === store }, didImport: { refreshes += 1 })
        do {
            _ = try await command.perform { active = other; return (source, .copy) }
            Issue.record("A replaced destination must be rejected")
        } catch { #expect(error.localizedDescription.contains("target changed")) }
        #expect(await store.snapshot() == before)
        #expect(await other.snapshot() == otherBefore)
        active = store
        #expect(try await command.perform { nil } == false)
        #expect(await store.snapshot() == before)
        let provider = NSItemProvider(object: source as NSURL)
        let imported = try await command.perform {
            let bytes: Data = try await withCheckedThrowingContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    if let data { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
                }
            }
            let url = try #require(URL(dataRepresentation: bytes, relativeTo: nil))
            #expect(url.isFileURL && url == source)
            return (url, .copy)
        }
        #expect(imported)
        #expect(refreshes == 1)
        #expect(await store.snapshot().assets.count == before.assets.count + 1)
        #expect(await other.snapshot() == otherBefore)
        #expect(try Data(contentsOf: source) == Data("Original".utf8))
        try await store.close(); try await other.close()
    }

    @Test func workflowImportFailureReachesVisibleCommandWithoutSuccessCallback() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Import.dproject"), name: "Import")
        let engine = ImportNoInferenceEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "never",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in })
        let controller = WorkflowController(services: .init(store: store, session: runtime,
            resolveText: { throw WorkflowIssue("No model") }, resolveImage: { throw WorkflowIssue("No model") }))
        await controller.load()
        let before = await store.snapshot()
        let invalid = root.appendingPathComponent("Invalid.mp4")
        let bytes = Data("This is not a video".utf8); try bytes.write(to: invalid)
        var refreshed = 0
        let command = WorkbenchAssetImportCommand(store: store, controller: controller,
            staleMessage: "target changed", isCurrent: { true }, didImport: { refreshed += 1 })
        do {
            _ = try await command.perform { (invalid, .copy) }
            Issue.record("Invalid media must reach the command caller, not report success")
        } catch { #expect(!error.localizedDescription.isEmpty) }
        #expect(refreshed == 0)
        #expect(await store.snapshot() == before)
        #expect(controller.availableAssets.isEmpty && controller.runs.isEmpty)
        #expect(try Data(contentsOf: invalid) == bytes)
        let valid = root.appendingPathComponent("Valid.txt")
        try Data("Full original content".utf8).write(to: valid)
        let result = try await command.perform { (valid, .copy) }
        #expect(result && refreshed == 1 && controller.availableAssets.count == 1)
        #expect(controller.runs.isEmpty)
        #expect(await engine.calls == 0)
        try await store.close()
    }

    @Test func removedSelectionKeepsLabelsWithoutInventingAnotherSelection() throws {
        let fixture = NativeTabFixture()
        defer { fixture.close() }
        fixture.content.selection.value = 1
        fixture.content.preferences.appearance = WorkbenchAppearance(lightweight: true)
        #expect(try fixture.update().selectedSegment == 1)
        fixture.content.choices = [(0, "A"), (2, "C")]
        let tabs = try fixture.update()
        try #require(tabs.segmentCount == 2)
        #expect(tabs.label(forSegment: 0) == "A" && tabs.label(forSegment: 1) == "C")
        #expect(tabs.selectedSegment == -1)
        #expect(!tabs.isSelected(forSegment: 0) && !tabs.isSelected(forSegment: 1))
        #expect(fixture.content.selection.value == 1 && fixture.content.selection.requests.isEmpty)
        try tabs.sendTabAction(1)
        #expect(fixture.content.selection.requests == [2])
    }

    @Test func migratedCommandsResolveThroughBothLanguageResources() throws {
        let keys = ["quick", "workflow", "models", "nodeLibrary", "assetLibrary", "expandNodes", "expandAssets", "importAsset", "save", "projectFiles", "workspaceFiles", "independent", "quickDestination", "enableQuick", "legacy", "saveFilter", "exportLocation", "addDocument", "manageNodes", "project", "currentContent", "recent", "advanced", "currentProject", "temporary", "switchHelp", "legacyHelp", "noProject", "temporaryHelp", "exportHelp", "documentHelp", "noDocument", "staleImport", "libraryScope", "legacyChanged"]
        for locale in ["zh-Hans", "en"] {
            let language = UILanguageStore(preferredLanguages: [locale]); try language.select(locale)
            for key in keys {
                let text = layoutText(language, key, arguments: ["name": "User title", "source": "Document A", "target": "Graph B"])
                #expect(!text.isEmpty && !text.contains("layoutInteraction.") && !text.contains("{"), "Resolve the actual bundled sentence, including placeholders")
            }
            #expect(layoutText(language, "quick") == (locale == "en" ? "Quick Generation" : "快速生成"))
            #expect(layoutText(language, "workflow") == (locale == "en" ? "Node Workflow" : "节点工作流"))
            #expect(layoutText(language, "currentProject", arguments: ["name": "User title"]).contains("User title"))
        }
    }

    @Test(arguments: QuickCategory.allCases)
    func fullNodeLibraryKeepsQuickCategoryIntersection(category: QuickCategory) {
        let cache = SharedLibraryProjectionCache()
        _ = cache.entries(models: [], readiness: [:], tools: [], projects: [], language: nil, metadata: [:], tags: ModelNodeTagStore())
        let expected = cache.selection(canvasMode: nil, family: category).filter { $0.item.kind == .model || $0.item.kind == .component }
        let actual = cache.selection(canvasMode: .nodes, family: category)
        #expect(actual == expected && !actual.isEmpty)
    }
}

private actor ImportNoInferenceEngine: InferenceEngine {
    private(set) var calls = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        calls += 1
        throw WorkflowIssue("Import must not run inference")
    }
}
