import DTestSupport
import AppKit
import DInference
import Foundation
import DWorkbench
import SwiftUI
import Testing
import XCTest
@testable import UI

// Native focus and update probes are process-wide, so these host tests cannot overlap.
@Suite("Chat presentation boundaries", .serialized)
@MainActor struct ChatPresentationTests {
    @Test(arguments: ["quick", "chat", "workflow"])
    func actualHostsShareResponsiveCenterWidthsWithoutChangingOwners(kind: String) async throws {
        var state = ChatState(); let session = ChatSession(title: "Layout owner")
        state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state, withWorkflowOwner: true)
        let quick = QuickGenerationController(store: store) { throw DIssue("Layout must not infer") }
        await quick.load()
        let controller = try #require(model.projectSession.workflow)
        let graphs = controller.graphs
        let sidebars = WorkbenchSidebarState(); sidebars.trailing = true
        var sizes: [String: CGSize] = [:]
        let content: AnyView
        switch kind {
        case "quick": content = AnyView(QuickGenerationView(quick: quick, model: model, selectedResults: .constant([:]), onChooseModel: {}, onSettingsToCanvas: { _ in }, onResultToCanvas: { _ in }, onValueToCanvas: { _ in }))
        case "chat": content = AnyView(ChatWorkbenchView(chat: chat, model: model, onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {}))
        default: content = AnyView(WorkflowCanvasView(controller: controller, onTextModel: {}, onImageModel: {}, onImport: { _ in }, onDestination: {}, onPublishText: {}, onReturnText: { _ in }))
        }
        let host = NSHostingView(rootView: content.environment(\.workbenchSidebars, sidebars)
            .environment(\.workbenchLayoutObservation, { sizes[$0] = $1 }))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1440, height: 820), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for width: CGFloat in [1440, 1080, 900, 1280, 1080] {
            host.frame.size = .init(width: width, height: 820)
            let shell = WorkbenchShellLayout(viewport:.init(width:width,height:820),navigationTop:48,
                requested:sidebars.requestedWidths(at: width),leading:true,trailing:true)
            let expected = kind == "workflow" ? width - 32 : shell.center.width
            try await host.waitForTestLayout {
                guard let current = sizes[kind + "-center"] else { return false }
                return abs(current.width - expected) < 1
            }
            let measured = try #require(sizes[kind + "-center"])
            #expect(abs(measured.width - expected) < 1, "\(kind) width \(width): \(measured.width) vs \(expected)")
            print("D_HOST_LAYOUT", kind, width, measured.width, expected)
        }
        #expect(controller.graphs == graphs && controller.runs.isEmpty && quick.state.runs.isEmpty && chat.selectedSession?.id == session.id)
        try await quick.flush(); _ = await model.projectSession.requestClose(); try await close(store, root: root)
    }

    @Test func inactiveWorkflowRetainsNativeViewportAndRestoresReceivers() async throws {
        let (_, model, store, root) = try await fixture(ChatState(), withWorkflowOwner: true)
        let tags = ModelNodeTagStore()
        func pane(_ visible: Bool) -> some View {
            RetainedContentHost(content: WorkflowHostView(model: model, nodeTags: tags),
                visible: visible, identifier: "workflow-retained-surface",
                fallbackSize: CGSize(width: 760, height: 500))
        }
        let host = NSHostingView(rootView: pane(true))
        host.frame = .init(x: 0, y: 0, width: 1057, height: 520)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        func settle() async throws {
            try await host.waitForTestLayout()
        }
        try await settle()
        let probe = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
        let scroll = try #require(probe.enclosingScrollView)
        let receivers = descendants(host).filter { !$0.registeredDraggedTypes.isEmpty }
        #expect(!receivers.isEmpty && receivers.allSatisfy { !$0.isHiddenOrHasHiddenAncestor })
        // Exercise the existing viewport callback, not a second navigation state.
        probe.onWheel(12, .init(x: 120, y: 100), scroll.contentView.bounds.origin, scroll.contentView.bounds.size)
        try await settle()
        scroll.contentView.scroll(to: .init(x: 300, y: 400)); scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        let documentSize = try #require(scroll.documentView).frame.size
        let offset = scroll.contentView.bounds.origin
        let graph = model.projectSession.workflow?.graph
        for visible in [false, true] {
            host.rootView = pane(visible); try await settle()
            #expect(descendants(host).contains { $0 === probe })
            #expect(receivers.allSatisfy { receiver in descendants(host).contains { $0 === receiver } })
            #expect(receivers.allSatisfy { !$0.registeredDraggedTypes.isEmpty })
            #expect(receivers.allSatisfy { $0.isHiddenOrHasHiddenAncestor == !visible })
            #expect(try #require(scroll.documentView).frame.size == documentSize)
            #expect(abs(scroll.contentView.bounds.minX - offset.x) < 1)
            #expect(abs(scroll.contentView.bounds.minY - offset.y) < 1)
            #expect(model.projectSession.workflow?.graph == graph)
        }
        _ = await model.projectSession.requestClose()
        try await close(store, root: root)
    }

    let fixtureRoot = URL(fileURLWithPath:
        ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory(), isDirectory: true)

    func renderFixture(_ chat: ChatController, model: WorkbenchModel, width: CGFloat,
                               inspector: Bool = false, scrolledUp: Bool = false, preparation: String = "settings",
                               inspect: (NSView) -> Void = { _ in }) async throws -> [String: CGRect] {
        var rectangles: [String: CGRect] = [:]
        let view = ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}, initialPreparationTab: preparation, initialInspectorVisible: inspector,
            initiallyFollowsBottom: !scrolledUp, initiallyHasNewContent: scrolledUp)
            .observingLayout { rectangles[$0] = $1 }
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 640)
        host.layoutSubtreeIfNeeded()
        try await host.waitForTestLayout { !rectangles.isEmpty }
        host.layoutSubtreeIfNeeded()
        inspect(host)
        if let directory = ProcessInfo.processInfo.environment["D_CHAT_PRESENTATION_EVIDENCE"],
           let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                let name = chat.selectedSession?.title ?? "empty"
                let output = URL(fileURLWithPath: directory, isDirectory: true)
                    .appendingPathComponent(name.replacingOccurrences(of: "/", with: "_") + "-\(Int(width)).png")
                do { try png.write(to: output, options: .withoutOverwriting) }
                catch { Issue.record("Fixture image write failed: \(error)") }
            }
        }
        return rectangles
    }

    func descendants(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap(descendants)
    }

    func horizontallyInside(_ rectangle: CGRect?, width: CGFloat) -> Bool {
        guard let rectangle else { return false }
        return rectangle.width > 0 && rectangle.minX >= -1 && rectangle.maxX <= width + 1
    }

    func node() throws -> WorkflowNode {
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        // Match the controlled engine used by this fixture, independently of catalog defaults.
        node.parameters["maximumOutputTokens"] = .integer(256)
        node.parameters["outputMode"] = .text("response")
        node.parameters["task"] = .text("")
        node.parameters["messagesJSON"] = .text("[]")
        return node
    }

    func attempt(sessionID: UUID, user: ChatMessage, assistant: ChatMessage,
                         status: ChatAttempt.Status, raw: String, node: WorkflowNode) -> ChatAttempt {
        var value = ChatAttempt(id: assistant.attemptID!, sessionID: sessionID, userMessageID: user.id,
            assistantMessageID: assistant.id, node: node,
            messagesJSON: "[]", inputs: [:], systemPrompt: "", status: status)
        value.rawText = raw
        return value
    }

    #if DEBUG
    // These cases share process-wide diagnostic counters and observers.
    @Test(.serialized, arguments:[false,true]) func categoryPickerFramedPreviewDoesNotInvalidateWorkbench(localGlass:Bool) async throws {
        let root = fixtureRoot.appendingPathComponent("category-drag-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: ChatPresentationNoInference(), backendID: "presentation.fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: ChatPresentationMemorySettings())
        await project.createProject(at: root.appendingPathComponent("Drag.dproject"))
        let fixtureStore = try #require(project.currentStore)
        var navigation = QuickCreationState(); navigation.navigation = QuickNavigationState(selected: .text)
        try await fixtureStore.saveQuickCreationState(navigation, expectedRevision: 0)
        await project.enableProjectQuick(); await project.openWorkflow()
        do {
        let quick = try #require(project.projectQuick)
        let chat = try #require(project.chat)
        let model = WorkbenchModel(projectSession: project)
        if localGlass {
            let wallpaper = root.appendingPathComponent("wallpaper.png")
            try chatFixturePNG.write(to: wallpaper, options: .withoutOverwriting)
            model.chatDisplaySettings = ChatDisplayPreferencesState(settings: ChatPresentationMemorySettings(),
                appearanceDirectory: root.appendingPathComponent("Appearance"))
            await model.chatDisplaySettings.importWallpaper(wallpaper)
            try #require(model.chatDisplaySettings.wallpaperURL() != nil)
        }
        let library = ModelLibraryModel(library: try await ModelLibrary(stateDirectory: root.appendingPathComponent("models")))
        var libraryReady = false
        WorkbenchCategoryUpdateProbe.phaseObserver = { if $0 == "initial-library-ready" { libraryReady = true } }
        defer { WorkbenchCategoryUpdateProbe.phaseObserver = nil }
        let host = NSHostingView(rootView: DualWorkbenchView(model: model, quickModel: model,
            quick: quick, library: library, nodeTags: ModelNodeTagStore(), metadata: nil))
        let window = NativeTabFixture.Window(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer {
            WorkbenchCategoryUpdateProbe.workbenchBody = nil
            WorkbenchCategoryUpdateProbe.retainedUpdate = nil
            window.close()
        }
        // The asynchronous first library projection is setup, not drag work.
        // Await its real completion rather than assuming a fixed 250 ms warm-up.
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !libraryReady && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(libraryReady)
        try await host.waitForTestLayout()
        let receiver = try NativeTabFixture.categories(in: host)
        let initial = receiver.convert(receiver.bounds, to: host)
        #expect(initial.width == WorkbenchDesign.Shell.navContextWidth)
        #expect(receiver.trackingMode == .selectOne && !receiver.isContinuous)
        try #require(receiver.isEnabled && receiver.selectedSegment == 0 && quick.category == .text)
        var rootUpdates = 0, retainedUpdates = 0
        WorkbenchCategoryUpdateProbe.workbenchBody = { rootUpdates += 1 }
        WorkbenchCategoryUpdateProbe.retainedUpdate = { retainedUpdates += 1 }
        let background = WorkbenchBackgroundCounters.snapshot
        let before = chat.state
        let selection = quick.category
        // Exercise native transient selection and local drag events without
        // entering AppKit tracking or manufacturing a business callback.
        var visited = Set<Int>()
        for tick in 1...36 {
            let position = tick <= 24 ? CGFloat(tick) / 8 : 3 - CGFloat(tick - 24) / 6
            try receiver.dragSample(at: position)
            try await Task.sleep(for: .milliseconds(16))
            visited.insert(receiver.selectedSegment)
            #expect(quick.category == selection && chat.state == before)
        }
        #expect(visited == Set(QuickCategory.allCases.indices))
        #expect(receiver.convert(receiver.bounds, to: host) == initial)
        #expect(rootUpdates == 0 && retainedUpdates == 0)
        #expect(WorkbenchBackgroundCounters.snapshot.decodes == background.decodes)
        #expect(WorkbenchBackgroundCounters.snapshot.blurs == background.blurs)
        print("CATEGORY_PREVIEW localGlass=\(localGlass) decodes=0 blurs=0 injections=36 root=\(rootUpdates) retained=\(retainedUpdates) visited=\(visited.count)")
        let releaseStart = ProcessInfo.processInfo.systemUptime
        var phases: [String] = []
        WorkbenchCategoryUpdateProbe.phaseObserver = { phases.append($0) }
        defer { WorkbenchCategoryUpdateProbe.phaseObserver = nil }
        try #require(receiver.selectedSegment == 1)
        try receiver.sendCurrentTabAction()
        try await host.waitForTestLayout { quick.category == QuickCategory.allCases[1] && rootUpdates > 0 }
        #expect(quick.category == QuickCategory.allCases[1])
        #expect(rootUpdates > 0)
        #expect(phases.filter { $0 == "category-changed" }.count == 1)
        #expect(try NativeTabFixture.categories(in: host) === receiver)
        #expect(receiver.selectedSegment == 1 && receiver.convert(receiver.bounds, to: host) == initial)
        print("CATEGORY_RELEASE localGlass=\(localGlass) commit=1 root=\(rootUpdates) retained=\(retainedUpdates) observedAfterMs=\((ProcessInfo.processInfo.systemUptime-releaseStart)*1000) phases=\(phases) visibleFrame=NOT_MEASURED")
        #expect(chat.state == before)
        } catch { _ = await project.requestClose(); throw error }
        _ = await project.requestClose()
    }

    #endif

    func fixture(_ state: ChatState,
                         engine: any InferenceEngine = ChatPresentationNoInference(),
                         withWorkflowOwner: Bool = false,
                         prepare: ((ProjectStore) async throws -> ChatState)? = nil) async throws
        -> (ChatController, WorkbenchModel, ProjectStore, URL) {
        let root = fixtureRoot.appendingPathComponent("chat-presentation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "presentation.fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: ChatPresentationMemorySettings())
        let store: ProjectStore
        if withWorkflowOwner {
            await project.createProject(at: root.appendingPathComponent("Fixture.dproject"))
            store = try #require(project.currentStore)
            #expect(project.chat == nil, "The fixture must have only one chat writer")
        } else {
            store = try await ProjectStore.create(at: root.appendingPathComponent("Fixture.dproject"), name: "Chat fixture")
        }
        let savedState = try await prepare?(store) ?? state
        if !savedState.sessions.isEmpty { _ = try await store.saveChatState(savedState, expectedRevision: 0) }
        let runtime = WorkbenchSession(engine: engine, backendID: "presentation.fixture",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
            shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        let chat = ChatController(store: store) {
            WorkflowServices(store: store, session: runtime) { _, identity in
                .init(identity: identity, reference: .init(directory: root, revision: identity),
                      backendID: "fixture.text", operationID: WorkflowModelRoutes.qwen35,
                      textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                            profile: TextExecutionCapability.qwen35VLMProfile))
            }
        }
        await chat.load()
        if withWorkflowOwner {
            await project.openWorkflow()
            #expect(project.workflow != nil)
            #expect(project.chat == nil)
        }
        return (chat, WorkbenchModel(projectSession: project), store, root)
    }

    func close(_ store: ProjectStore, root: URL) async throws {
        try await store.close()
        try FileManager.default.removeItem(at: root)
    }

    @Test func emptyConversationRealViewFixture() async throws {
        let (chat, model, store, root) = try await fixture(ChatState())
        #expect(chat.selectedSession == nil)
        let layout = try await renderFixture(chat, model: model, width: 1080, inspector: true) { host in
            let browser = descendants(host).first { $0.accessibilityIdentifier() == "chat-right-conversations" }
            #expect(browser?.isHiddenOrHasHiddenAncestor == false)
        }
        for key in ["glass-chat-search", "glass-chat-filter"] {
            #expect(abs(try #require(layout[key]).height - 32) < 1)
        }
        #expect(horizontallyInside(layout["empty-conversation"], width: 1080))
        // The retained empty draft is editable before the first real message;
        // rendering it must not create a conversation or send anything.
        #expect(horizontallyInside(layout["composer"], width: 1080))
        #expect(chat.selectedSession == nil && chat.state.sessions.isEmpty)
        try await close(store, root: root)
    }

    @Test func transferPreservesWordsAndLiteralBlocks() {
        let code = "~~~swift\n- **literal**\n~~~"
        let text = "Intro\n# **First**\n1. __Second__\n> third\n* fourth\n- fifth\n" + code
        #expect(PicturePrompt.plain(text) == "Intro\nFirst\nSecond\nthird\nfourth\nfifth\n" + code)
        let literal = "file__v2__final `**code**`"
        #expect(PicturePrompt.plain(literal + " **标题**") == literal + " 标题")
        #expect(PicturePrompt.plain("2 ** 3\n    **literal**") == "2 ** 3\n    **literal**")
    }

    @Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["D_CHAT_SAMPLE_LIVE"] == "1"),
          arguments: [false, true])
    func start03LiveTailSamples(readEarlier: Bool) async throws {
        var session = ChatSession(title: "Bottom follow fixture")
        session.configuration = try node(); session.draft = "Render the table"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        try await withHostedStream(state) { engine, chat, model in
            var rectangles: [String: CGRect] = [:]
            let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
                onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {})
                .observingLayout { rectangles[$0] = $1 })
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 1080, height: 612),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; HostingControlClick.presentKeyWindow(window)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            try await host.waitForTestLayout { rectangles["transcript"] != nil }
            try await chat.send(sessionID: session.id)
            try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions != 0 }
            // A CPU fixture token is the literal " sky" plus a separator. No model tokenizer.
            let leaf = try #require(chat.selectedSession?.selectedLeafID)
            let key = "message-\(leaf.uuidString)"
            var held: CGFloat?
            let start = ContinuousClock.now
            var thought = "", answer = ""
            for second in 1...12 {
                for tick in 0..<5 {
                    let chunk = String(repeating: " sky", count: 10) + "\n"
                    if second <= 10 {
                        let next = String(repeating: chunk, count: 6)
                        thought += next
                        await engine.think(next)
                    } else {
                        let next = String(repeating: chunk, count: 3)
                        answer += next
                        await engine.body(next)
                    }
                    let ms = (second - 1) * 1000 + tick * 150 + 150
                    try await Task.sleep(until: start + .milliseconds(ms), clock: .continuous)
                }
                try await Task.sleep(until: start + .seconds(second), clock: .continuous)
                host.layoutSubtreeIfNeeded()
                let row = try #require(rectangles[key])
                let port = try #require(rectangles["transcript"])
                print("LIVE", readEarlier, second, "bottom", row.maxY - port.maxY, "top", row.minY, "height", row.height)
                if let held { #expect(abs(row.minY - held) <= 1) }
                else { #expect(abs(row.maxY - port.maxY) <= 1) }
                if readEarlier && second == 5 {
                    @MainActor func scroll(_ view: NSView) -> NSScrollView? {
                        if String(reflecting: type(of: view)).contains("ChatReadingMarker") { return view.enclosingScrollView }
                        for child in view.subviews { if let result = scroll(child) { return result } }
                        return nil
                    }
                    let scroller = try #require(scroll(host))
                    let center = scroller.convert(CGPoint(x: scroller.bounds.midX, y: scroller.bounds.midY), to: nil)
                    for (phase, delta) in [(1, 0), (2, 100), (2, 100), (4, 0)] {
                        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                            wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0))
                        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
                        let positioned = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: center,
                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
                        cg.location = try #require(positioned.cgEvent).location
                        let base = try #require(NSEvent(cgEvent: cg))
                        window.sendEvent(FixtureWheel(base: base, owner: window, point: center))
                        try await Task.sleep(for: .milliseconds(20))
                        print("LIVE-WHEEL", phase, base.scrollingDeltaY, scroller.contentView.bounds)
                    }
                    try await Task.sleep(for: .milliseconds(125))
                    held = row.minY + 200
                }
                if readEarlier && second == 8 {
                    let button = try #require(rectangles["bottom-button"])
                    let point = host.convert(.init(x: button.midX, y: host.isFlipped ? button.midY : host.bounds.height - button.midY), to: nil)
                    try #require(HostingControlClick.send(from: point, to: nil, in: window))
                    held = nil
                }
            }
            await engine.drain(response: .init(rawText: thought + answer, reasoningText: thought, finalText: answer, finishReason: .stop))
            await chat.waitForCompletion()
        }
    }

    @Test func mediumWindowInspectorDoesNotCoverPrimaryActions() async throws {
        var session = try answeredSession(raw: "Keep the original answer", status: .completed)
        session.draft = "Unsent 中文 👩🏽‍🎨"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        let layout = try await renderFixture(chat, model: model, width: 1_057, inspector: true)
        let inspector = try #require(layout["inspector-pane"])
        for key in ["composer-send", "change-model", "paths"] {
            let control = try #require(layout[key])
            #expect(horizontallyInside(control, width: 1_057))
            #expect(!control.intersects(inspector), "\(key) must remain outside the inspector")
        }
        #expect(chat.selectedSession?.draft == session.draft)
        try await close(store, root: root)
    }

    func answeredSession(raw: String, status: ChatAttempt.Status) throws -> ChatSession {
        var session = ChatSession(title: "回答夹具")
        let user = ChatMessage(parentID: nil, role: .user, text: "请回答")
        let assistant = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        let configuration = try node()
        session.configuration = configuration
        session.messages = [user, assistant]
        session.attempts = [attempt(sessionID: session.id, user: user, assistant: assistant,
            status: status, raw: raw, node: configuration)]
        session.selectedLeafID = assistant.id
        return session
    }

    @Test func everyModelRunControlSharesNumericAndSaveAdmission() {
        var session = ChatSession()
        session.configuration = WorkflowNode(operationID: "d.model.qwen35-9b", title: "Qwen")
        let invalid = Set([session.id.uuidString + ":temperature"])
        #expect(!ChatRunAdmission.allows(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: false, invalidFields: invalid))
        session.draft = "发送"
        #expect(!ChatRunAdmission.allowsSend(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: false, invalidFields: invalid))
        #expect(ChatRunAdmission.allows(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: false, invalidFields: []))
        #expect(ChatRunAdmission.allowsSend(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: false, invalidFields: []))
        session.draft = " "
        #expect(ChatRunAdmission.allows(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: false, invalidFields: []))
        #expect(!ChatRunAdmission.allowsSend(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: false, invalidFields: []))
        #expect(!ChatRunAdmission.allows(session, isRunning: false, hasPendingSave: true,
            hasSaveIssue: false, invalidFields: []))
        #expect(!ChatRunAdmission.allows(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: true, invalidFields: []))
        session.archived = true
        #expect(!ChatRunAdmission.allows(session, isRunning: false, hasPendingSave: false,
            hasSaveIssue: false, invalidFields: []))
    }

    @Test func sharedAssetDropRequiresExactStoreInstance() {
        let project = UUID(), original = UUID(), copy = UUID()
        #expect(ChatAssetDropScope.accepts(projectID: project, instanceID: original,
            manifestProjectID: project, manifestInstanceID: original))
        #expect(!ChatAssetDropScope.accepts(projectID: project, instanceID: original,
            manifestProjectID: project, manifestInstanceID: copy))
        #expect(!ChatAssetDropScope.accepts(projectID: UUID(), instanceID: original,
            manifestProjectID: project, manifestInstanceID: original))
        #expect(!ChatAssetDropScope.accepts(projectID: project, instanceID: nil,
            manifestProjectID: project, manifestInstanceID: copy))
        // Even the original cannot disambiguate a legacy payload by itself.
        #expect(!ChatAssetDropScope.accepts(projectID: project, instanceID: nil,
            manifestProjectID: project, manifestInstanceID: project))
    }

    @Test func sidePanesCollapseBeforeConversationIsClipped() {
        // The new floating panels reserve a 16-point gap, not the former divider.
        #expect(!ChatPresentationLayout.showsSidebar(width: 707, requested: true))
        #expect(ChatPresentationLayout.showsSidebar(width: 708, requested: true))
        #expect(!ChatPresentationLayout.showsInspector(width: 1011, requested: true, sidebar: true))
        #expect(ChatPresentationLayout.showsInspector(width: 1012, requested: true, sidebar: true))
        #expect(!ChatPresentationLayout.showsInspector(width: 735, requested: true, sidebar: false))
        #expect(ChatPresentationLayout.showsInspector(width: 736, requested: true, sidebar: false))
        #expect(ChatPresentationLayout.dismissesNarrowPanel(.inspector, width: 1_300,
            sidebarRequested: true, inspectorRequested: true))
        #expect(!ChatPresentationLayout.dismissesNarrowPanel(.inspector, width: 960,
            sidebarRequested: true, inspectorRequested: true))
        #expect(ChatPresentationLayout.messageWidth == 760)
        #expect(ChatPresentationLayout.minimumBodyWidth == 432)
    }

    @Test func delayedRestoreCannotApplyToAnotherVisitToSameSession() {
        let a = UUID(), b = UUID(), anchor = UUID()
        let first = ChatScrollRestoration(sessionID: a, followsBottom: false, anchor: anchor)
        let other = ChatScrollRestoration(sessionID: b, followsBottom: true, anchor: nil)
        let returnVisit = ChatScrollRestoration(sessionID: a, followsBottom: false, anchor: UUID())
        #expect(first.isCurrent(sessionID: a, pending: first))
        #expect(!first.isCurrent(sessionID: b, pending: other))
        #expect(!first.isCurrent(sessionID: a, pending: returnVisit))
        #expect(!first.isCurrent(sessionID: a, pending: nil))
        #expect(first.anchor == anchor && !first.followsBottom)
    }

    @Test func delayedBottomRestoreUsesCurrentSiblingWithoutChangingHistory() throws {
        let question = ChatMessage(parentID: nil, role: .user, text: "Question")
        let first = ChatMessage(parentID: question.id, role: .assistant, text: "First")
        let second = ChatMessage(parentID: question.id, role: .assistant, text: "Second")
        var captured = ChatSession(title: "Restore branch")
        captured.messages = [question, first, second]; captured.selectedLeafID = first.id
        captured.draft = "保留 👩🏽‍🎨"
        let restore = ChatScrollRestoration(sessionID: captured.id, followsBottom: true, anchor: nil)
        var state = ChatState(); state.sessions = [captured]; state.selectedSessionID = captured.id
        // This is the state change across the restoration task's yield, not a
        // fabricated scroll gesture or a claim of native window acceptance.
        state.sessions[0].selectedLeafID = second.id
        let beforeResolve = state
        let current = try #require(restore.currentSession(in: state, pending: restore))
        let path = try current.path(to: current.selectedLeafID)
        #expect(captured.selectedLeafID == first.id)
        #expect(current.selectedLeafID == second.id && path.last?.id == second.id)
        #expect(!path.contains { $0.id == first.id })
        #expect(current.messages == captured.messages && current.draft == captured.draft)
        #expect(state == beforeResolve)
        #expect(restore.currentSession(in: state, pending: nil) == nil)
        state.selectedSessionID = UUID()
        #expect(restore.currentSession(in: state, pending: restore) == nil)
    }

    @Test func realWorkbenchResizePreservesInspectorComposition() async throws {
        let session = try answeredSession(raw: "正文", status: .completed)
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        var rectangles: [String: CGRect] = [:]
        let view = ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}, initialInspectorVisible: true,
            initialSettingsVisible: true)
            .observingLayout { rectangles[$0] = $1 }
        let host = NSHostingView(rootView: view)
        host.frame = .init(x: 0, y: 0, width: 1300, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        try await host.waitForTestLayout { rectangles["composer-send"] != nil }
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first {
            $0.accessibilityIdentifier() == "chat-system-\(session.id.uuidString)"
        })
        #expect(window.makeFirstResponder(editor))
        editor.setMarkedText("pinyin", selectedRange: .init(location: 6, length: 0),
                             replacementRange: .init(location: NSNotFound, length: 0))
        for width: CGFloat in [1290, 1273, 1057, 1000, 993, 1300] {
            window.setContentSize(.init(width: width, height: 700))
            try await host.waitForTestLayout { abs(host.frame.width - width) < 1 }
            #expect(descendants(host).contains { $0 === editor })
            #expect(!editor.isHiddenOrHasHiddenAncestor)
            #expect(editor.hasMarkedText() && window.firstResponder === editor)
            if width - 32 >= 1012 {
                let pane = try #require(rectangles["inspector-pane"])
                for key in ["composer-send", "change-model", "paths"] {
                    let control = try #require(rectangles[key])
                    #expect(!control.intersects(pane), "\(key) covered at \(width)")
                }
            }
        }
        try await close(store, root: root)
    }

}



/// D-CLOSE-01 1.5: a click on any part of an input box that is not a control starts typing.
extension ChatPresentationTests {
    private func sweepComposer(_ box: CGRect, host: NSView, window: NSWindow, editor: NSTextView) async throws -> (tried: Int, missed: [CGPoint]) {
        let controls = HostingControlClick.controlFrames(in: host).map { host.convert(window.convertFromScreen($0), from: nil) }
            .filter { $0.intersects(box) && $0.width < box.width - 1 }
        try #require(!controls.isEmpty, "The box must expose its buttons")
        // Both boxes round their corners; stay inside the outline.
        let area = box.insetBy(dx: 4, dy: 4), corner: CGFloat = 24
        var tried = 0, missed: [CGPoint] = []
        for y in stride(from: area.minY, through: area.maxY, by: max(6, area.height / 8)) {
            for x in stride(from: area.minX + corner, through: area.maxX - corner, by: area.width / 24) {
                let point = CGPoint(x: x, y: y)
                guard !controls.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(point) }) else { continue }
                window.makeFirstResponder(nil)
                try #require(window.firstResponder !== editor)
                try #require(HostingControlClick.send(from: host.convert(point, to: nil), to: nil, in: window))
                for _ in 0..<8 where window.firstResponder !== editor { try await Task.sleep(for: .milliseconds(5)) }
                tried += 1
                if window.firstResponder !== editor { missed.append(CGPoint(x: x - box.minX, y: y - box.minY)) }
            }
        }
        return (tried, missed)
    }

    @Test(arguments: ["", "First line\nSecond line"]) func chatBoxBlankSpaceStartsTyping(draft: String) async throws {
        var session = ChatSession(title: "Blank space"); session.configuration = try node(); session.draft = draft
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        var frames: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}).observingLayout { frames[$0] = $1 })
        host.frame = .init(x: 0, y: 0, width: 1080, height: 640)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        try await host.waitForTestLayout()
        let editor = try #require(descendants(host).compactMap { $0 as? FileDropTextView }.first)
        let result = try await sweepComposer(try #require(frames["composer-capsule"]), host: host, window: window, editor: editor)
        #expect(result.tried > 40)
        #expect(result.missed.isEmpty, "Blank points that did not start typing: \(result.missed)")
        #expect(chat.selectedSession?.draft == draft && !chat.isRunning)
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func imageBoxBlankSpaceStartsTyping() async throws {
        let (_, model, store, root) = try await fixture(ChatState())
        let quick = QuickGenerationController(store: store) { throw DIssue("Focus must not infer") }
        await quick.load()
        quick.selectCategory(.image)
        if quick.draft == nil { quick.select(operationID: "d.image.generate", modelID: "fixture:image") }
        let draft = try #require(quick.draft)
        let host = NSHostingView(rootView: QuickGenerationView(quick: quick, model: model,
            selectedResults: .constant([:]), onChooseModel: {}, onSettingsToCanvas: { _ in },
            onResultToCanvas: { _ in }, onValueToCanvas: { _ in })
            .environment(\.workbenchSidebars, WorkbenchSidebarState()))
        host.frame = .init(x: 0, y: 0, width: 1080, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        try await host.waitForTestLayout()
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier().hasPrefix("quick-field-") })
        let box = try #require(HostingControlClick.control("quick-composer", in: host)).frame
        let result = try await sweepComposer(host.convert(window.convertFromScreen(box), from: nil), host: host, window: window, editor: editor)
        #expect(result.tried > 40)
        #expect(result.missed.isEmpty, "Blank points that did not start typing: \(result.missed)")
        #expect(quick.draft?.id == draft.id && quick.state.runs.isEmpty)
        try await quick.flush(); try await close(store, root: root)
    }

    @Test func invalidSeedNoticeStaysBelowTheDescription() async throws {
        let (_, model, store, root) = try await fixture(ChatState())
        let quick = QuickGenerationController(store: store) { throw DIssue("Layout must not infer") }
        await quick.load()
        quick.selectCategory(.image)
        if quick.draft == nil { quick.select(operationID: "d.image.generate", modelID: "fixture:image") }
        let draft = try #require(quick.draft)
        let field = try #require(WorkflowRegistry.standard.definition(for: draft.node)?.fields
            .first { ["task", "promptText"].contains($0.id) })
        quick.setParameter(field.id, value: .text("A quiet harbor at dawn"), draftID: draft.id)
        quick.setParameter("seed", value: .text("not a seed"), draftID: draft.id)
        #expect(quick.inputIssue != nil)
        let host = NSHostingView(rootView: QuickGenerationView(quick: quick, model: model,
            selectedResults: .constant([:]), onChooseModel: {}, onSettingsToCanvas: { _ in },
            onResultToCanvas: { _ in }, onValueToCanvas: { _ in })
            .environment(\.workbenchSidebars, WorkbenchSidebarState()))
        host.frame = .init(x: 0, y: 0, width: 1080, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        try await host.waitForTestLayout()
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier().hasPrefix("quick-field-") })
        let words = window.convertToScreen(editor.convert(editor.bounds, to: nil))
        let notice = try #require(HostingControlClick.control("quick-input-issue", in: host)).frame
        let box = try #require(HostingControlClick.control("quick-composer", in: host)).frame
        #expect(notice.height > 0 && notice.maxY <= words.minY, "notice \(notice) description \(words)")
        #expect(box.contains(notice), "notice \(notice) box \(box)")
        try await quick.flush(); try await close(store, root: root)
    }
}
