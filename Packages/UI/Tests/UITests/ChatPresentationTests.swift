import DTestSupport
import AppKit
import DInference
import Foundation
import DWorkbench
import SwiftUI
import Testing
import XCTest
@testable import UI

private actor ChatPresentationNoInference: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        throw DIssue("Presentation fixture must not run inference")
    }
}

private actor ChatPresentationStreamEngine: InferenceEngine {
    private var outcomeWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        let text = String(repeating: "流式文字与 Unicode 👩🏽‍🎨\n", count: 100)
        return .init(id: request.id, events: AsyncThrowingStream { continuation in
            continuation.yield(.textDelta(text)); continuation.finish()
        }, cancel: { await self.release() }, outcome: {
            await self.waitForRelease()
            return .cancelled
        })
    }
    private func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { outcomeWaiter = $0 }
    }
    func release() {
        released = true
        outcomeWaiter?.resume(); outcomeWaiter = nil
    }
}

private actor ChatPresentationGatedStreamEngine: InferenceEngine {
    private var continuation: AsyncThrowingStream<InferenceOutput, Error>.Continuation?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var drained = false
    private var completedResponse: TextResponse?
    private(set) var cancellationSeen = false
    private(set) var submissions = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions += 1
        let pair = AsyncThrowingStream<InferenceOutput, Error>.makeStream()
        continuation = pair.continuation
        return .init(id: request.id, events: pair.stream,
            cancel: { await self.cancel() }, outcome: {
                await self.waitForDrain()
                return await self.result()
            })
    }
    func emit(_ text: String) { continuation?.yield(.textDelta(text)) }
    func body(_ text: String) { continuation?.yield(.textPartial(raw: text, reasoning: "", text: text)) }
    func think(_ text: String) { continuation?.yield(.textPartial(raw: text, reasoning: text, text: "")) }
    private func cancel() { cancellationSeen = true; continuation?.finish() }
    private func waitForDrain() async {
        if drained { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func result() -> RunOutcome {
        if let completedResponse { return .completed(.init(textResponse: completedResponse)) }
        return .cancelled
    }
    func drain(response: TextResponse? = nil) {
        completedResponse = response
        drained = true; continuation?.finish()
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class ChatPresentationMemorySettings: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func removeObject(forKey key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
}

private let chatFixturePNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==")!

@MainActor private final class HeightReadProbe: NSTextView {
    private(set) var stringReads = 0
    override var string: String {
        get { stringReads += 1; return super.string }
        set { super.string = newValue }
    }
}

// Native focus and update probes are process-wide, so these host tests cannot overlap.
@Suite("Chat presentation boundaries", .serialized)
@MainActor struct ChatPresentationTests {
    @Test func repeatedTextAndMarkdownConfigurationBaseline() {
        let clock = ContinuousClock(), text = String(repeating: "中文 input 👩🏽‍🎨 paragraph ", count: 500)
        var total: CGFloat = 0
        let measureTime = clock.measure {
            for _ in 0..<100 {
                total += NativeTextEditor.fittedHeight(text: text, font: .systemFont(ofSize: 17),
                    width: 560, range: 30...160)
            }
        }
        let configTime = clock.measure {
            for _ in 0..<100 { _ = ChatMarkdownPresentation.config(for: ChatDisplayPreferences()) }
        }
        #expect(total == 16_000)
        print("R15_TEXT baseline100=\(measureTime) markdownConfig100=\(configTime)")
    }

    @Test func nativeHeightCacheTracksEditsCompositionAndCappedParagraphTail() {
        let editor = NSTextView(), coordinator = NativeTextEditor.Coordinator()
        editor.delegate = coordinator
        let text = String(repeating: "中文 input 👩🏽‍🎨 paragraph ", count: 500)
        coordinator.update(editor, value: text, isEditable: true, onEdit: { _ in }, pointSize: 17)
        let clock = ContinuousClock()
        let elapsed = clock.measure { for _ in 0..<100 { _ = coordinator.fittedHeight(editor, width: 560, range: 30...160) } }
        #expect(coordinator.heightMeasurements == 1)
        print("R15_TEXT cached100=\(elapsed) measurements=\(coordinator.heightMeasurements)")
        func accurate(_ width: CGFloat = 560, _ range: ClosedRange<CGFloat> = 30...160) {
            #expect(coordinator.fittedHeight(editor, width: width, range: range) ==
                NativeTextEditor.fittedHeight(text: editor.string, font: editor.font!, width: width, range: range))
        }
        editor.string = "短"; accurate()
        editor.string = String(repeating: "long line\n", count: 400); accurate()
        let bounded = coordinator.heightMeasurements
        for _ in 0..<36 { editor.textStorage?.append(NSAttributedString(string: "tail ")) ; accurate() }
        #expect(coordinator.heightMeasurements == bounded)
        accurate(280); accurate(280, 35...120)
        editor.font = .systemFont(ofSize: 22); accurate(280)
        let longValue = editor.string
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 2048), with: "")
        accurate(); editor.string = longValue; accurate()
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: editor.string.utf16.count), with: "same")
        accurate(); let before = coordinator.heightMeasurements
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 4), with: "改了相同")
        accurate(); #expect(coordinator.heightMeasurements > before)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: editor.selectedRange())
        accurate(); editor.unmarkText(); accurate(180)
        editor.font = .systemFont(ofSize: 24); accurate(180); accurate(180, 40...100)
        editor.string = ""; accurate()
    }

    @Test func editorPublishesStableLongUTF8AndAcceptsByteExactReplacement() throws {
        let text = String(repeating: "e\u{301}👩🏽‍💻", count: 12000)
        let editor = NSTextView(), coordinator = NativeTextEditor.Coordinator()
        var published: String?
        coordinator.update(editor, value: "", isEditable: true, onEdit: { published = $0 })
        let storage = try #require(editor.textStorage)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
        let copy = try #require(published)
        #expect(copy.isContiguousUTF8)
        #expect(copy.utf8.elementsEqual(text.utf8))
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        coordinator.update(editor, value: copy, isEditable: true, onEdit: { _ in })
        #expect(editor.selectedRange() == NSRange(location: 0, length: 2))
        let replacement = text.precomposedStringWithCanonicalMapping
        #expect(replacement == text && !replacement.utf8.elementsEqual(text.utf8))
        coordinator.update(editor, value: replacement, isEditable: true, onEdit: { _ in })
        #expect(editor.string.utf8.elementsEqual(replacement.utf8))
        #expect(copy.utf8.elementsEqual(text.utf8))
    }

    @Test func longDraftHeightAfterNativeEditMatchesStringMeasurement() throws {
        let editor = HeightReadProbe(frame: NSRect(x: 0, y: 0, width: 560, height: 160))
        let coordinator = NativeTextEditor.Coordinator()
        let storage = try #require(editor.textStorage)
        let clock = ContinuousClock()
        editor.font = .systemFont(ofSize: 17)
        let narrow = String(repeating: "\u{200b}", count: 4096)
        let long = String(repeating: "中文x", count: 149_790)
        for (draft, suffix) in [(long, ""), (narrow, ""), (narrow, "\n")] {
            editor.string = draft + suffix
            _ = coordinator.fittedHeight(editor, width: 560, range: 30...160)
            storage.replaceCharacters(in: NSRange(location: draft.utf16.count, length: 0), with: "界")
            let selection = editor.selectedRange()
            let before = coordinator.heightMeasurements
            let reads = editor.stringReads
            var height: CGFloat = 0
            let elapsed = clock.measure {
                height = coordinator.fittedHeight(editor, width: 560, range: 30...160)
            }
            let delta = editor.stringReads - reads
            let expected = draft + "界" + suffix
            print("R5_HEIGHT bytes=\(expected.utf8.count) stringReads=\(delta) elapsed=\(elapsed)")
            #expect(coordinator.heightMeasurements == before + 1)
            #expect(editor.selectedRange() == selection)
            #expect(editor.string.utf8.elementsEqual(expected.utf8))
            let font = editor.font ?? .preferredFont(forTextStyle: .body)
            #expect(height == NativeTextEditor.fittedHeight(text: expected, font: font, width: 560, range: 30...160))
        }
    }

    @Test func longSingleParagraphHeightAndUTF16Selection() {
        let font = NSFont.systemFont(ofSize: 17)
        let editor = NSTextView()
        let coordinator = NativeTextEditor.Coordinator()
        for text in [String(repeating: "中文👩🏽‍💻", count: 5000), String(repeating: "x", count: 64000),
                     String(repeating: "e\u{301}", count: 1200), String(repeating: "\u{200b}", count: 9000)] {
            for width: CGFloat in [310, 560, 2100] {
                let full = (text as NSString).boundingRect(with: NSSize(width: width - 22, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
                #expect(NativeTextEditor.fittedHeight(text: text, font: font, width: width, range: 30...160)
                    == min(160, max(30, ceil(full.height) + 12)))
            }
        }
        editor.string = "0123456"
        editor.setSelectedRange(.init(location: 3, length: 0))
        coordinator.update(editor, value: "a👩🏽‍💻", isEditable: true, onEdit: { _ in },
            pointSize: 17, sendsOnReturn: false, onSubmit: nil)
        #expect(editor.selectedRange() == NSRange(location: 1, length: 0))
    }

    @Test func chatSamplingFirstClickReplacesEditedTextAndUndoesAllSix() async throws {
        let application = NSApplication.shared
        let previousPolicy = application.activationPolicy()
        application.setActivationPolicy(.regular)
        defer { application.setActivationPolicy(previousPolicy) }
        var session = ChatSession(title: "Sampling controls")
        var config = try node()
        config.parameters.merge([
            "temperature": .decimal(0.31), "topP": .decimal(0.58), "topK": .integer(8),
            "minP": .decimal(0.06), "presencePenalty": .decimal(0.4), "repetitionPenalty": .decimal(1.08)
        ]) { _, value in value }
        session.configuration = config
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        let language = UILanguageStore(preferredLanguages: ["en"])
        let view = ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}, initialSettingsVisible: true)
        let host = NSHostingView(rootView: view.environment(\.dLanguageStore, language))
        let window = NSWindow(contentRect: .init(x: 30, y: 30, width: 1100, height: 860),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        // Keep activation and focus run-loop stops inside this AppKit host.
        // Otherwise SwiftPM can exit successfully before executing assertions.
        @MainActor func settle() {
            let until = Date(timeIntervalSinceNow: 0.18)
            repeat {
                host.layoutSubtreeIfNeeded()
                CFRunLoopRunInMode(.defaultMode, 0.02, false)
            } while Date() < until
        }
        do {
            HostingControlClick.presentKeyWindow(window)
            settle()
            let page = try #require(descendants(host).first { $0.accessibilityIdentifier() == "chat-left-settings" })
            // Require the actual rendered control. This is a mouse test, not an
            // AX exposure test. Never call its action or mutate expansion state.
            @MainActor func reveal(_ id: String) throws -> NSView {
                let marker = try #require(descendants(page).first {
                    $0.identifier?.rawValue == id && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty
                })
                marker.scrollToVisible(marker.bounds)
                settle()
                try #require(marker.window === window && !marker.visibleRect.isEmpty)
                return marker
            }
            @MainActor func click(_ marker: NSView) throws {
                let target = NSAccessibilityElement()
                let rect = marker.convert(marker.bounds, to: nil)
                try #require(marker.visibleRect.contains(CGPoint(x: marker.bounds.midX, y: marker.bounds.midY)))
                target.setAccessibilityFrame(window.convertToScreen(rect))
                var delivered = false
                let loop = CFRunLoopGetCurrent()
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
                    delivered = HostingControlClick.send(to: target, in: host)
                }
                CFRunLoopRunInMode(.defaultMode, 0.15, false)
                try #require(delivered)
            }
            try click(reveal("chat-advanced-disclosure"))
            settle()
            let temperature = try #require(descendants(page).compactMap { $0 as? NSTextField }.first {
                $0.isEditable && $0.stringValue == "0.31"
            })
            let beforeModel = try #require(chat.selectedSession?.configuration)
            let row = try #require(WorkflowQwenSampling.recommended(operationID: config.operationID,
                thinking: WorkflowQwenSampling.usesThinking(config.parameters)))
            @MainActor func editTemperature() throws -> NSTextView {
                var textEditor: NSTextView?
                let loop = CFRunLoopGetCurrent()
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
                    temperature.selectText(nil)
                    guard let editor = temperature.currentEditor() as? NSTextView,
                          editor === window.firstResponder else { return }
                    textEditor = editor
                    editor.insertText("0.3", replacementRange: editor.selectedRange())
                }
                CFRunLoopRunInMode(.defaultMode, 0.15, false)
                return try #require(textEditor)
            }
            let editor = try editTemperature()
            try #require(editor === window.firstResponder)
            settle()
            let original = try #require(chat.selectedSession?.configuration?.parameters)
            let originalText = chat.parameterText
            try #require(original["temperature"] == .decimal(0.3) && row.count == 6 &&
                row.allSatisfy { original[$0.key] != $0.value })
            let button = try reveal("qwen-use-recommended-sampling")
            try #require(window.firstResponder === editor)
            try click(button)
            settle()
            try #require(row.allSatisfy { chat.selectedSession?.configuration?.parameters[$0.key] == $0.value })
            let undo = NSSelectorFromString("undo:")
            try #require(NSApp.sendAction(undo, to: nil, from: NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")))
            settle()
            #expect(chat.selectedSession?.configuration?.parameters == original)
            #expect(chat.parameterText == originalText)
            #expect(chat.selectedSession?.configuration?.id == beforeModel.id)
            try await chat.flush()
        } catch {
            try await close(store, root: root)
            throw error
        }
        try await close(store, root: root)
    }

    @Test func draftUpdatesDoNotRebuildUnchangedNativeMessageRows() async throws {
        var session = ChatSession(title: "Row isolation")
        for index in 0..<12 {
            session.messages.append(.init(parentID: session.messages.last?.id,
                role: index.isMultiple(of: 2) ? .user : .assistant, text: "Message \(index)",
                importedSource: .init(format: ChatInterchange.sourceFormat, version: ChatInterchange.sourceVersion,
                    sourceSHA256: String(repeating: "a", count: 64), sourceIndex: index)))
        }
        session.selectedLeafID = session.messages.last?.id; session.draft = "draft"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        var browserUpdates = 0
        var materializedRows = Set<UUID>()
        ChatRowUpdateProbe.body = { materializedRows.insert($0) }
        ChatRowUpdateProbe.browserBody = { browserUpdates += 1 }
        defer { ChatRowUpdateProbe.body = nil; ChatRowUpdateProbe.browserBody = nil }
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
            onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {}, initialInspectorVisible: true))
        host.frame = .init(x: 0, y: 0, width: 1100, height: 800)
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        func allViews(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + allViews($0) } }
        #expect(session.messages.contains { materializedRows.contains($0.id) })
        // Materialize the retained history host for this offscreen dependency
        // measurement. This is not an assertion of native tab/AX interaction.
        let browser = try #require(allViews(host).first { $0.accessibilityIdentifier() == "chat-right-conversations" })
        browser.isHidden = false; browser.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        try #require(browserUpdates > 0)
        var updates: [UUID: Int] = [:]
        ChatRowUpdateProbe.body = { updates[$0, default: 0] += 1 }
        browserUpdates = 0
        for index in 0..<36 {
            try chat.updateDraft("draft \(index)", sessionID: session.id)
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(16))
        }
        print("R15_CHAT draft36 oldRowBodies=\(updates.values.reduce(0,+)) browserBodies=\(browserUpdates)")
        #expect(updates.isEmpty && browserUpdates == 0)
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func rowAdmissionRefreshesArchiveWhileAnotherGateAlreadyDisablesIt() async throws {
        let app = NSApplication.shared, activationPolicy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(activationPolicy) }
        var session = ChatSession(title: "Admission")
        session.configuration = try node()
        let message = ChatMessage(parentID: nil, role: .user, text: "Question")
        session.messages = [message]; session.selectedLeafID = message.id
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        chat.invalidParameterFields = [session.id.uuidString + ":temperature"]
        var frames: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
            onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {}).observingLayout { frames[$0] = $1 })
        host.frame = .init(x: 0, y: 0, width: 1100, height: 800)
        func settle() async throws { for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(15)) } }
        func views(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + views($0) } }
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        HostingControlClick.presentKeyWindow(window)
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if window.isVisible && window.isKeyWindow && host.window === window { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(window.isVisible && window.isKeyWindow && host.window === window,
                     "Visible chat host must be ready before testing menu admission")
        func generateEnabled() async throws -> Bool {
            let rect = try #require(frames["message-menu-" + message.id.uuidString])
            let target = NSAccessibilityElement()
            target.setAccessibilityIdentifier("chat-message-actions-" + message.id.uuidString)
            target.setAccessibilityFrame(window.convertToScreen(host.convert(rect, to: nil)))
            try #require(HostingControlClick.send(to: target, in: host), "Hosted action trigger delivery unavailable")
            try await settle()
            let popupContainer = try #require(host.superview)
            let popup = try #require(views(popupContainer).compactMap { $0 as? WorkbenchPopupOverlay }.first)
            defer { popup.cancel(restoreFocus: false) }
            // D-UI-MENU-01 WP4 (6a2a8b44) places Generate directly in the user-message menu.
            let button = try #require(views(popup).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "generate" })
            return button.isEnabled
        }
        try await settle(); #expect(try await !generateEnabled())
        try chat.setArchived(true, sessionID: session.id); try await settle()
        chat.invalidParameterFields = []; try await settle()
        #expect(try await !generateEnabled())
        try chat.setArchived(false, sessionID: session.id); try await settle()
        #expect(try await generateEnabled())
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func sidebarMorphKeepsRetainedForegroundOutsideAnimationUpdates() async throws {
        var builds = 0, updates = 0
        WorkbenchCategoryUpdateProbe.retainedUpdate = { updates += 1 }
        defer { WorkbenchCategoryUpdateProbe.retainedUpdate = nil }
        func pane(open: Bool) -> some View {
            WorkbenchSidebar(leading: true, expanded: open, title: "Fixture", identifier: "fixture-toggle",
                hostIdentifier: "fixture-host", toggle: {}) {
                    let _ = { builds += 1 }()
                    NativeTextEditor(value: "保留输入", editEpoch: 0, isEditable: true, onEdit: { _ in })
                }
        }
        let host = NSHostingView(rootView: pane(open: true))
        host.frame = .init(x: 0, y: 0, width: 320, height: 650)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<90 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await settle()
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first)
        builds = 0; updates = 0
        host.rootView = pane(open: false); try await settle()
        #expect(editor.isHiddenOrHasHiddenAncestor)
        host.rootView = pane(open: true); try await settle()
        #expect(descendants(host).contains { $0 === editor })
        #expect(!editor.isHiddenOrHasHiddenAncestor && editor.string == "保留输入")
        print("SIDEBAR_MORPH builds=\(builds) retainedUpdates=\(updates) transitions=2 visibleFrames=NOT_MEASURED")
        #expect(builds <= 6 && updates <= 6, "Only endpoint/reveal updates may reach the retained foreground")
    }

    @Test func sidebarRevealCancellationAndOwnerDisableHideNativeReceiver() async throws {
        try #require(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        func pane(open: Bool, enabled: Bool = true) -> some View {
            WorkbenchSidebar(leading: true, expanded: open, title: "Fixture", identifier: "fixture-toggle",
                hostIdentifier: "fixture-host", toggle: {}) {
                    NativeTextEditor(value: "保留输入", editEpoch: 0, isEditable: true, onEdit: { _ in })
                }.disabled(!enabled)
        }
        let host = NSHostingView(rootView: pane(open: true))
        host.frame = .init(x: 0, y: 0, width: 260, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(80)); host.layoutSubtreeIfNeeded()
        }
        try await settle()
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first)
        func reaches(_ editor: NSTextView) -> Bool {
            let area = editor.visibleRect
            let point = editor.convert(CGPoint(x: area.midX, y: area.midY), to: nil)
            guard !area.isEmpty, let hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point) else { return false }
            return hit === editor || hit.isDescendant(of: editor)
        }
        #expect(reaches(editor))
        #expect(window.makeFirstResponder(editor))
        host.rootView = pane(open: true, enabled: false); try await settle()
        #expect(editor.isHiddenOrHasHiddenAncestor && window.firstResponder !== editor)
        host.rootView = pane(open: false); try await settle()
        host.rootView = pane(open: true); try await settle()
        // Close before the pending reveal completes; it must not reopen an old receiver.
        host.rootView = pane(open: false); try await settle()
        try await Task.sleep(for: .milliseconds(800)); try await settle()
        #expect(editor.isHiddenOrHasHiddenAncestor)
        host.rootView = pane(open: true)
        try await settle()
        // Opening lays the retained page out at once and only then fades it in. Until
        // that finishes, an expired reveal must not hand the old receiver any input.
        #expect(!reaches(editor), "An expired reveal must not bypass the new opening transition")
        #expect(window.firstResponder !== editor)
        // Allow width delay, spring and content fade before checking the retained editor.
        try await waitForTestState(.milliseconds(820)) {
            host.layoutSubtreeIfNeeded()
            return reaches(editor)
        }
        #expect(descendants(host).contains { $0 === editor })
        #expect(!editor.isHiddenOrHasHiddenAncestor && editor.string == "保留输入")
        #expect(reaches(editor), "The finished reveal hands input back")
        #expect(window.firstResponder !== editor)
    }

    @Test func quickPitchHasNoEmptyPromptPlateAndUsesSharedCenter() async throws {
        let (_, model, store, root) = try await fixture(ChatState())
        let quick = QuickGenerationController(store: store) { throw DIssue("Layout must not infer") }
        await quick.load()
        quick.select(operationID: "d.music.pitch", modelID: "fixture:exact-pitch")
        let draftID = quick.draft?.id
        let sidebars = WorkbenchSidebarState()
        var sizes: [String: CGSize] = [:]
        let host = NSHostingView(rootView: QuickGenerationView(quick: quick, model: model,
            selectedResults: .constant([:]), onChooseModel: {}, onSettingsToCanvas: { _ in },
            onResultToCanvas: { _ in }, onValueToCanvas: { _ in })
            .environment(\.workbenchSidebars, sidebars)
            .environment(\.workbenchLayoutObservation, { sizes[$0] = $1 }))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for width: CGFloat in [1280, 1080] {
            for right in [false, true] {
                sidebars.trailing = right; host.frame.size = .init(width: width, height: 820)
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
                let input = try #require(sizes["quick-input"]), center = try #require(sizes["quick-center"])
                #expect(input.height < 130, "Pitch has no prompt editor; its plate must not reserve an empty 180pt field")
                #expect(abs(input.width - (center.width - 24)) < 1, "The input plate has the specified 12pt inset at each side of the visible center")
            }
        }
        #expect(quick.draft?.id == draftID && quick.state.runs.isEmpty)
        try await quick.flush(); try await close(store, root: root)
    }

    @Test func quickSidebarsStayOpenAcrossCategoriesAtMinimumWindow() async throws {
        var state = ChatState(); let session = ChatSession(title: "Shared sidebar fixture")
        state.sessions = [session]; state.selectedSessionID = session.id
        let (_, model, store, root) = try await fixture(state)
        let quick = QuickGenerationController(store: store) { throw DIssue("No inference permitted") }
        await quick.load()
        let sidebars = WorkbenchSidebarState(); sidebars.trailing = true
        let host = NSHostingView(rootView: QuickGenerationView(quick: quick, model: model,
            selectedResults: .constant([:]), onChooseModel: {}, onSettingsToCanvas: { _ in },
            onResultToCanvas: { _ in }, onValueToCanvas: { _ in })
            .environment(\.workbenchSidebars, sidebars))
        host.frame = .init(x: 0, y: 0, width: 1080, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        var previousLeft: NSView?, previousRight: NSView?
        for category: QuickCategory in [.image, .video, .audio, .text] {
            quick.selectCategory(category)
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120)); host.layoutSubtreeIfNeeded()
            let left = try #require(descendants(host).first { $0.accessibilityIdentifier() == "quick-settings-host" })
            let right = try #require(descendants(host).first { $0.accessibilityIdentifier() == "quick-assets-host" })
            #expect(!left.isHiddenOrHasHiddenAncestor && !right.isHiddenOrHasHiddenAncestor)
            let leftFrame = left.convert(left.bounds, to: host), rightFrame = right.convert(right.bounds, to: host)
            #expect(leftFrame.width == 240 && rightFrame.width == 240)
            #expect(rightFrame.minX - leftFrame.maxX >= 408)
            if let previousLeft, let previousRight { #expect(left === previousLeft && right === previousRight) }
            previousLeft = left; previousRight = right
        }
        #expect(quick.state.runs.isEmpty)
        try await quick.flush(); try await close(store, root: root)
    }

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
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
            let shell = WorkbenchShellLayout(viewport:.init(width:width,height:820),navigationTop:48,
                requested:sidebars.requestedWidths(at: width),leading:true,trailing:true)
            let expected = kind == "workflow" ? width - 32 : shell.center.width
            let measured = try #require(sizes[kind + "-center"])
            #expect(abs(measured.width - expected) < 1, "\(kind) width \(width): \(measured.width) vs \(expected)")
            print("D_HOST_LAYOUT", kind, width, measured.width, expected)
        }
        #expect(controller.graphs == graphs && controller.runs.isEmpty && quick.state.runs.isEmpty && chat.selectedSession?.id == session.id)
        try await quick.flush(); _ = await model.projectSession.requestClose(); try await close(store, root: root)
    }

    @Test func sharedSidebarsCoexistAndRetainInputWhenCollapsed() async throws {
        let session = try answeredSession(raw: "保留阅读正文", status: .completed)
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        let sidebars = WorkbenchSidebarState(); sidebars.trailing = true
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {})
            .observingLayout { rectangles[$0] = $1 }.environment(\.workbenchSidebars, sidebars))
        host.frame = .init(x: 0, y: 0, width: 1080, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        let left = try #require(descendants(host).first { $0.accessibilityIdentifier() == "chat-sessions-host" })
        let right = try #require(descendants(host).first { $0.accessibilityIdentifier() == "chat-inspector-host" })
        let editor = try #require(descendants(left).compactMap { $0 as? NSTextView }.first {
            $0.accessibilityIdentifier() == "chat-system-\(session.id.uuidString)"
        })
        let composer = try #require(descendants(host).compactMap { $0 as? FileDropTextView }.first)
        #expect(!left.isHiddenOrHasHiddenAncestor && !right.isHiddenOrHasHiddenAncestor)
        for key in ["composer-send", "paths"] {
            let control = try #require(rectangles[key])
            #expect(!control.intersects(try #require(rectangles["sessions-pane"])))
            #expect(!control.intersects(try #require(rectangles["inspector-pane"])))
        }
        #expect(window.makeFirstResponder(editor))
        editor.setMarkedText("pinyin", selectedRange: .init(location: 6, length: 0),
                             replacementRange: .init(location: NSNotFound, length: 0))
        // The other pane can close and reopen without touching this editor or IME.
        func awaitHidden(_ pane: NSView) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.5
            while !pane.isHiddenOrHasHiddenAncestor && ProcessInfo.processInfo.systemUptime < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        sidebars.trailing = false; try await settle()
        #expect(right.hitTest(.init(x: right.bounds.midX, y: right.bounds.midY)) == nil)
        #expect(editor.hasMarkedText() && window.firstResponder === editor)
        try await awaitHidden(right)
        #expect(right.isHiddenOrHasHiddenAncestor && !left.isHiddenOrHasHiddenAncestor)
        sidebars.trailing = true
        try await Task.sleep(for: .milliseconds(800)); try await settle()
        #expect(editor.hasMarkedText() && window.firstResponder === editor)
        sidebars.leading = false; try await settle()
        #expect(left.hitTest(.init(x: left.bounds.midX, y: left.bounds.midY)) == nil)
        #expect(window.firstResponder !== editor)
        try await awaitHidden(left)
        #expect(left.isHiddenOrHasHiddenAncestor && !right.isHiddenOrHasHiddenAncestor)
        sidebars.leading = true
        try await Task.sleep(for: .milliseconds(800)); try await settle()
        #expect(descendants(host).contains { $0 === editor })
        #expect(descendants(host).contains { $0 === composer })
        #expect(!left.isHiddenOrHasHiddenAncestor && !right.isHiddenOrHasHiddenAncestor)
        try await close(store, root: root)
    }

    @Test func completeComposerGrowsFromShortDraftWithoutReplacingInput() async throws {
        var session = ChatSession(title: "Composer size")
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}).observingLayout { rectangles[$0] = $1 })
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        for size in [CGSize(width: 1280, height: 820), CGSize(width: 1080, height: 580)] {
            host.frame.size = size; host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            let editor = try #require(descendants(host).compactMap { $0 as? FileDropTextView }.first)
            let scroll = try #require(editor.enclosingScrollView)
            #expect(scroll.frame.height >= 25 && scroll.frame.height <= 36)
            #expect(abs(try #require(rectangles["composer-capsule"]).height - 48) < 1)
            window.makeFirstResponder(editor)
            editor.insertText("Short draft", replacementRange: .init(location: 0, length: editor.string.utf16.count))
            try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
            #expect(scroll.frame.height <= 36)
            let shortPlate = try #require(rectangles["composer-capsule"])
            #expect(ChatComposerShape(multiline: false).path(in: shortPlate) == Capsule().path(in: shortPlate))
            let longDraft = String(repeating: "Long draft line\n", count: 40)
            editor.insertText(longDraft,
                replacementRange: .init(location: 0, length: editor.string.utf16.count))
            try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
            #expect(descendants(host).compactMap { $0 as? FileDropTextView }.first === editor)
            let font = try #require(editor.font)
            let tenLines = NativeTextEditor.fittedHeight(text: String(repeating: "M\n", count: 9) + "M",
                font: font, width: 320, range: 0...CGFloat.greatestFiniteMagnitude)
            #expect(scroll.frame.height > 100 && scroll.frame.height <= tenLines)
            let composer = try #require(rectangles["composer"])
            #expect(composer.contains(try #require(rectangles["composer-send"])))
            let capsule = try #require(rectangles["composer-capsule"])
            let outline = ChatComposerShape(multiline: true).path(in: capsule)
            #expect(outline.contains(CGPoint(x: capsule.minX + 12, y: capsule.minY + 12)))
            #expect(!Capsule().path(in: capsule).contains(CGPoint(x: capsule.minX + 12, y: capsule.minY + 12)),
                    "Multiline text must no longer be surrounded by giant capsule ends")
            for key in ["composer-editor", "composer-send"] {
                let bounds = try #require(rectangles[key])
                for point in [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                              CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)] {
                    #expect(outline.contains(point), "Native editor and action corners must stay inside the continuous rounded outline")
                }
            }
            #expect(editor.frame.height > scroll.contentView.bounds.height + 1)
            editor.breakUndoCoalescing()
            let undo = try #require(editor.undoManager)
            // Each real key press ends its own event group. These edits run without
            // events, so close the open group here or one Undo would revert them all.
            while undo.groupingLevel > 0 { undo.endUndoGrouping() }
            undo.beginUndoGrouping()
            editor.insertText("", replacementRange: .init(location: 0, length: editor.string.utf16.count))
            while undo.groupingLevel > 0 { undo.endUndoGrouping() }
            try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
            #expect(scroll.frame.height <= 36)
            #expect(editor.frame.height <= scroll.contentView.bounds.height + 1,
                    "A shortened draft must release the old document height and overlay gutter")
            #expect(abs(scroll.contentView.bounds.minY) <= 1)
            let clip = scroll.contentView
            let right = clip.convert(NSPoint(x: clip.bounds.maxX - 2, y: clip.bounds.minY + 12), to: host.superview)
            #expect(host.hitTest(right) === editor, "Right-edge typing must recover after shrinking")
            undo.undo()
            try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
            #expect(editor.string == longDraft && editor.frame.height > scroll.contentView.bounds.height + 1)
            undo.redo()
            try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
            #expect(editor.string.isEmpty && editor.frame.height <= scroll.contentView.bounds.height + 1)
        }
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func closedConversationPreservesDraftAndRestoresEditableComposer() async throws {
        var session = ChatSession(title: "Deleted input")
        session.draft = "Preserved draft"
        var choices = ChatContextChoices(); choices.deletedAt = Date(); session.contextChoices = choices
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}).observingLayout { rectangles[$0] = $1 })
        host.frame = .init(x: 0, y: 0, width: 1080, height: 720)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func waitForEditor(editable: Bool, marker: String? = nil) async throws {
            try await waitForTestState(.seconds(1)) {
                host.layoutSubtreeIfNeeded()
                if let marker, rectangles[marker]?.isEmpty != false { return false }
                let editors = descendants(host).compactMap { $0 as? FileDropTextView }
                guard editable else { return editors.isEmpty }
                return editors.first?.isEditable == true && editors.first?.string == session.draft
            }
        }
        try await waitForEditor(editable: false, marker: "composer-readonly")
        #expect(rectangles["composer-readonly"] != nil)
        #expect(descendants(host).compactMap { $0 as? FileDropTextView }.isEmpty,
                "Do not advertise a normal input field that silently rejects typing")
        #expect(chat.selectedSession?.contextChoices?.deletedAt != nil && chat.selectedSession?.draft == session.draft)
        try chat.setDeleted(false, sessionID: session.id); try await waitForEditor(editable: true)
        let editor = try #require(descendants(host).compactMap { $0 as? FileDropTextView }.first)
        #expect(editor.isEditable && editor.string == session.draft)
        try chat.setArchived(true, sessionID: session.id); try await waitForEditor(editable: false)
        #expect(descendants(host).compactMap { $0 as? FileDropTextView }.isEmpty)
        try chat.setArchived(false, sessionID: session.id); try await waitForEditor(editable: true)
        #expect(try #require(descendants(host).compactMap { $0 as? FileDropTextView }.first).isEditable)
        #expect(chat.selectedSession?.draft == session.draft && chat.state.sessions.count == 1)
        try chat.setArchived(true, sessionID: session.id)
        // A fixture-only closed store gives a deterministic save failure without
        // changing disk permissions or touching any user project.
        try await store.close()
        do { try await chat.flush(); Issue.record("Expected closed-store save failure") } catch {}
        #expect(chat.saveIssue != nil)
        try await waitForEditor(editable: false, marker: "composer-retry-save")
        #expect(rectangles["composer-retry-save"] != nil)
        try FileManager.default.removeItem(at: root)
    }

    @Test func composerFileDropHitRegionInCompleteHost() async throws {
        var session = ChatSession(title: "Drop geometry")
        session.draft = "落点测试：左侧区域｜右侧区域。保留这段草稿，不发送。"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state, withWorkflowOwner: true)
        for hiddenWorkflow in [false, true] {
            let content = ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
                onSavedAsset: { _ in }, onAssetsChanged: {})
            let host = NSHostingView(rootView: ChatBottomCompositionFixture(chat: chat, model: model,
                content: AnyView(content), includesHiddenWorkflow: hiddenWorkflow, libraryStore: nil))
            host.frame = .init(x: 0, y: 0, width: 1057, height: 520)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let editor = try #require(descendants(host).compactMap { $0 as? FileDropTextView }.first)
            let clip = try #require(editor.enclosingScrollView?.contentView)
            if hiddenWorkflow {
                let canvas = try #require(descendants(host).compactMap { $0 as? WorkflowCanvasViewportInput.ProbeView }.first)
                #expect(canvas.isHiddenOrHasHiddenAncestor,
                    "Inactive workflow must be natively hidden; opacity/hit-testing alone leaves drag destinations active")
            }
            #expect(editor.registeredDraggedTypes.contains(.fileURL), "Hit receiver must actually register file URLs; direct method calls bypass this prerequisite")
            for x in [CGFloat(2), clip.bounds.width * 0.25, clip.bounds.width * 0.5, clip.bounds.width - 2] {
                let local = NSPoint(x: clip.bounds.minX + x, y: clip.bounds.minY + 12)
                let inParent = clip.convert(local, to: host.superview)
                let hit = host.hitTest(inParent)
                #expect(hit === editor, "Visible composer point must hit its file receiver, hiddenWorkflow=\(hiddenWorkflow), x=\(x), hit=\(String(describing: hit)), clip=\(clip.bounds), editor=\(editor.frame), content=\(String(describing: editor.enclosingScrollView?.contentSize))")
            }
            #expect(chat.selectedSession?.draft == session.draft)
            #expect(chat.selectedSession?.attachments.isEmpty == true && chat.selectedSession?.messages.isEmpty == true)
        }
        _ = await model.projectSession.requestClose()
        try await close(store, root: root)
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
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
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

    @Test func libraryAttachmentCopiesFromExplicitInstanceWithoutSending() async throws {
        var session = ChatSession(title: "Destination"); session.draft = "保留草稿"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, _, destination, destinationRoot) = try await fixture(state)
        let (_, _, source, sourceRoot) = try await fixture(ChatState())
        do {
            let file = sourceRoot.appendingPathComponent("source.txt")
            let bytes = Data("跨项目原件 👩🏽‍🎨".utf8); try bytes.write(to: file)
            let published = try await source.importWorkflowFile(at: file)
            let original = await source.snapshot()
            let choice = try #require(try await ChatProjectAttachmentChoice.load(from: source).first)
            await #expect(throws: (any Error).self) { try await choice.adopt(in: chat, sessionID: session.id) }
            #expect(chat.selectedSession?.attachments.isEmpty == true)
            try await choice.adopt(in: chat, sessionID: session.id, from: source)
            let attachment = try #require(chat.selectedSession?.attachments.first)
            #expect(attachment.reference.projectID != published.record.reference.projectID)
            #expect(try await destination.workflowData(attachment.reference) == bytes)
            #expect(await source.snapshot() == original)
            #expect(try Data(contentsOf: file) == bytes)
            #expect(chat.selectedSession?.draft == session.draft && chat.selectedSession?.attempts.isEmpty == true)
            try await chat.flush()
            #expect(try await destination.chatState().sessions == chat.state.sessions)
            try await close(source, root: sourceRoot); try await close(destination, root: destinationRoot)
        } catch {
            try? await close(source, root: sourceRoot); try? await close(destination, root: destinationRoot); throw error
        }
    }

    @Test func publishedProjectAttachmentPreservesOwnerDraftAndVersion() async throws {
        var session = ChatSession(title: "Asset recipient")
        session.draft = "保留草稿 👩🏽‍🎨"
        let other = ChatSession(title: "Other conversation")
        var state = ChatState(); state.sessions = [session, other]; state.selectedSessionID = session.id
        let (chat, _, store, root) = try await fixture(state)
        do {
            let before = await store.snapshot()
            #expect(try await ChatProjectAttachmentChoice.load(from: store).isEmpty)
            #expect(await store.snapshot() == before)
            let file = root.appendingPathComponent("result.txt")
            let bytes = Data("Reading corner".utf8)
            try bytes.write(to: file)
            let published = try await store.importWorkflowFile(at: file)
            let choices = try await ChatProjectAttachmentChoice.load(from: store)
            let choice = try #require(choices.first { $0.reference == published.record.reference })
            try chat.selectSession(other.id)
            await #expect(throws: (any Error).self) { try await choice.adopt(in: chat, sessionID: session.id) }
            try chat.selectSession(session.id)
            let wrongInstance = ChatProjectAttachmentChoice(name: choice.name, reference: choice.reference, instanceID: UUID())
            await #expect(throws: (any Error).self) { try await wrongInstance.adopt(in: chat, sessionID: session.id) }
            #expect(chat.selectedSession?.attachments.isEmpty == true)
            try await choice.adopt(in: chat, sessionID: session.id)
            #expect(chat.selectedSession?.draft == session.draft)
            #expect(chat.selectedSession?.attachments.map(\.reference) == [published.record.reference])
            #expect(chat.selectedSession?.attempts.isEmpty == true)
            #expect(chat.state.sessions.first { $0.id == other.id }?.attachments.isEmpty == true)
            try await chat.flush()
            let saved = try await store.chatState()
            #expect(saved.sessions.first { $0.id == session.id }?.attachments.map(\.reference) == [published.record.reference])
            #expect(try Data(contentsOf: file) == bytes)
            try await close(store, root: root)
        } catch { try? await close(store, root: root); throw error }
    }

    @Test func replayRequiresRecordedSeedAndSafeSessionButNotCurrentDraftSettings() {
        var session = ChatSession()
        var node = WorkflowNode(operationID: "d.model.qwen35-9b", title: "Qwen")
        node.parameters["seed"] = .text("18446744073709551614")
        let attempt = ChatAttempt(sessionID: session.id, userMessageID: UUID(), assistantMessageID: UUID(),
            node: node, messagesJSON: "[]", inputs: [:], systemPrompt: "old", status: .completed)
        // An absent current configuration must not replace or invalidate a recorded request.
        session.configuration = nil
        #expect(ChatRunAdmission.allowsReplay(session, attempt: attempt, isRunning: false,
            hasPendingSave: false, hasSaveIssue: false))
        #expect(!ChatRunAdmission.allowsReplay(session, attempt: attempt, isRunning: true,
            hasPendingSave: false, hasSaveIssue: false))
        #expect(!ChatRunAdmission.allowsReplay(session, attempt: attempt, isRunning: false,
            hasPendingSave: true, hasSaveIssue: false))
        #expect(!ChatRunAdmission.allowsReplay(session, attempt: attempt, isRunning: false,
            hasPendingSave: false, hasSaveIssue: true))
        #expect(!ChatRunAdmission.allowsReplay(ChatSession(), attempt: attempt, isRunning: false,
            hasPendingSave: false, hasSaveIssue: false))
        node.parameters.removeValue(forKey: "seed")
        let oldUnseeded = ChatAttempt(sessionID: session.id, userMessageID: UUID(), assistantMessageID: UUID(),
            node: node, messagesJSON: "[]", inputs: [:], systemPrompt: "old", status: .completed)
        #expect(!ChatRunAdmission.allowsReplay(session, attempt: oldUnseeded, isRunning: false,
            hasPendingSave: false, hasSaveIssue: false))
    }

    private let fixtureRoot = URL(fileURLWithPath:
        ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory(), isDirectory: true)

    private func renderFixture(_ chat: ChatController, model: WorkbenchModel, width: CGFloat,
                               inspector: Bool = false, scrolledUp: Bool = false, preparation: String = "settings",
                               inspect: (NSView) -> Void = { _ in }) -> [String: CGRect] {
        var rectangles: [String: CGRect] = [:]
        let view = ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}, initialPreparationTab: preparation, initialInspectorVisible: inspector,
            initiallyFollowsBottom: !scrolledUp, initiallyHasNewContent: scrolledUp)
            .observingLayout { rectangles[$0] = $1 }
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 640)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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

    private func descendants(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap(descendants)
    }

    private func horizontallyInside(_ rectangle: CGRect?, width: CGFloat) -> Bool {
        guard let rectangle else { return false }
        return rectangle.width > 0 && rectangle.minX >= -1 && rectangle.maxX <= width + 1
    }

    fileprivate func node() throws -> WorkflowNode {
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        // Match the controlled engine used by this fixture, independently of catalog defaults.
        node.parameters["maximumOutputTokens"] = .integer(256)
        node.parameters["outputMode"] = .text("response")
        node.parameters["task"] = .text("")
        node.parameters["messagesJSON"] = .text("[]")
        return node
    }

    fileprivate func attempt(sessionID: UUID, user: ChatMessage, assistant: ChatMessage,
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
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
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
        try await Task.sleep(for: .milliseconds(250))
        #expect(quick.category == QuickCategory.allCases[1])
        #expect(rootUpdates > 0)
        #expect(phases.filter { $0 == "category-changed" }.count == 1)
        #expect(try NativeTabFixture.categories(in: host) === receiver)
        #expect(receiver.selectedSegment == 1 && receiver.convert(receiver.bounds, to: host) == initial)
        print("CATEGORY_RELEASE localGlass=\(localGlass) commit=1 root=\(rootUpdates) retained=\(retainedUpdates) observedAfterMs=\((ProcessInfo.processInfo.systemUptime-releaseStart)*1000) phases=\(phases) visibleFrame=NOT_MEASURED")
        #expect(chat.state == before)
        } catch { await project.closeProject(); throw error }
        await project.closeProject()
    }

    #endif

    fileprivate func fixture(_ state: ChatState,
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

    fileprivate func close(_ store: ProjectStore, root: URL) async throws {
        try await store.close()
        try FileManager.default.removeItem(at: root)
    }

    @Test func continuousStreamKeepsComposerStopReachableUntilDrain() async throws {
        var session = ChatSession(title: "可控连续流")
        for index in 0..<2 {
            session.messages.append(.init(parentID: session.messages.last?.id,
                role: index == 0 ? .user : .assistant, text: "Earlier message \(index)",
                importedSource: .init(format: ChatInterchange.sourceFormat, version: ChatInterchange.sourceVersion,
                    sourceSHA256: String(repeating: "a", count: 64), sourceIndex: index)))
        }
        session.selectedLeafID = session.messages.last?.id
        let oldIDs = Set(session.messages.map(\.id))
        session.configuration = try node(); session.draft = "保持原输入 👩🏽‍🎨"
        var closed = ChatSession(title: "Archived reference"); closed.archived = true
        var other = ChatSession(title: "Draft B")
        other.configuration = session.configuration
        var state = ChatState(); state.sessions = [session, other, closed]; state.selectedSessionID = session.id
        let engine = ChatPresentationGatedStreamEngine()
        let (chat, model, store, root) = try await fixture(state, engine: engine)
        var rectangles: [String: CGRect] = [:]
        let captureRoot = ProcessInfo.processInfo.environment["D_CHAT_SAMPLE_LIVE"] == "1"
            ? ProcessInfo.processInfo.environment["D_CHAT_PRESENTATION_EVIDENCE"] : nil
        var sampleWindow: NSWindow?
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
            onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {},
            initialInspectorVisible: captureRoot != nil)
            .observingLayout { rectangles[$0] = $1 })
        host.frame = .init(x: 0, y: 0, width: 900, height: 640)
        if captureRoot != nil {
            let window = NSWindow(contentRect: .init(x: 80, y: 110, width: 1100, height: 680),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            host.sizingOptions = []
            window.isReleasedWhenClosed = false
            window.contentView = host
            HostingControlClick.presentKeyWindow(window)
            sampleWindow = window
        }
        defer { sampleWindow?.orderOut(nil); sampleWindow?.contentView = nil; sampleWindow?.close() }
        func capture(_ name: String) throws {
            guard let sampleWindow, let captureRoot else { return }
            sampleWindow.displayIfNeeded()
            CATransaction.flush()
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            tool.arguments = ["-x", "-o", "-l\(sampleWindow.windowNumber)", captureRoot + "/owner-" + name + ".png"]
            try tool.run()
            tool.waitUntilExit()
            #expect(tool.terminationStatus == 0)
        }
        host.layoutSubtreeIfNeeded()
        try await chat.send(sessionID: session.id)
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions == 1 }
        #expect(await engine.submissions == 1)
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        var rowUpdates: [UUID: Int] = [:]
        ChatRowUpdateProbe.body = { rowUpdates[$0, default: 0] += 1 }
        defer { ChatRowUpdateProbe.body = nil }
        // Host exists before admission and stays mounted across multiple publications.
        for i in 0..<12 {
            await engine.emit("第\(i)段 é 👩🏽‍🎨\n")
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
        }
        #expect(chat.selectedSession?.attempts.first?.rawText.contains("第11段") == true)
        print("R15_STREAM oldRows=\(rowUpdates.filter { oldIDs.contains($0.key) }.values.reduce(0,+)) activeRows=\(rowUpdates.filter { !oldIDs.contains($0.key) }.values.reduce(0,+))")
        #expect(rowUpdates.filter { oldIDs.contains($0.key) }.isEmpty)
        #expect(rowUpdates.values.reduce(0,+) > 0)
        ChatRowUpdateProbe.body = nil
        let composer = rectangles["composer"]
        let stop = rectangles["composer-stop"]
        #expect(stop != nil, "Stop must be a stable primary action beside the input, not transcript chrome")
        if let stop, let composer { #expect(composer.contains(stop)) }
        let withInspector = renderFixture(chat, model: model, width: 1_057, inspector: true)
        let pane = try #require(withInspector["inspector-pane"])
        let visibleStop = try #require(withInspector["composer-stop"])
        #expect(!visibleStop.intersects(pane))
        #expect(horizontallyInside(visibleStop, width: 1_057))
        try capture("a")
        func visit(_ id: UUID) async throws {
            try chat.selectSession(id)
            rectangles.removeAll()
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
            #expect(chat.activeSessionID == session.id)
            #expect(await engine.submissions == 1)
        }
        try await visit(other.id)
        #expect(rectangles["composer-stop"] == nil)
        #expect(rectangles["composer-send"] != nil)
        try capture("b")
        try chat.updateDraft("Keep this draft", sessionID: other.id)
        #expect(chat.selectedSession?.draft == "Keep this draft")
        // A conversation started meanwhile shows the generating conversation's model at once.
        let fresh = try ChatNewConversation.create(in: chat, title: "Started meanwhile", language: nil)
        try await visit(fresh)
        let carried = try #require(chat.selectedSession?.configuration), source = try #require(session.configuration)
        #expect(carried.parameters["modelID"] == source.parameters["modelID"] && carried.operationID == source.operationID)
        #expect(carried.id != source.id && chat.selectedSession?.messages.isEmpty == true)
        let shown = HostingControlClick.displayedStrings(in: host)
        #expect(!shown.contains { $0.contains(workflowText(nil, "chat.noModel")) }, "The title must not say that no model is chosen")
        #expect(!ChatRunAdmission.allows(try #require(chat.selectedSession), isRunning: chat.isRunning, hasPendingSave: false, hasSaveIssue: false, invalidFields: chat.invalidParameterFields))
        let waiting = try #require(HostingControlClick.control("chat-send", in: host))
        #expect((waiting.object.value(forKey: "accessibilityEnabled") as? NSNumber)?.boolValue == false, "Sending waits for the other conversation")
        try await visit(closed.id)
        #expect(rectangles["composer-readonly"] != nil)
        #expect(rectangles["composer-stop"] == nil)
        try await visit(session.id)
        #expect(rectangles["composer-stop"] != nil)
        #expect(!chat.isCancelling && chat.canStopGeneration)
        #expect(chat.state.sessions.first(where: { $0.id == other.id })?.draft == "Keep this draft")
        try capture("back")
        let cancelling = Task { await chat.cancel() }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.cancellationSeen }
        #expect(await engine.cancellationSeen)
        #expect(chat.isRunning, "Cancellation must remain busy until the execution drains")
        var repeatedCancelReturned = false
        let secondCancellation = Task { await chat.cancel(); repeatedCancelReturned = true }
        try await Task.sleep(for: .milliseconds(30))
        #expect(!repeatedCancelReturned, "Repeated cancellation must also wait for drain")
        #expect(chat.canStopGeneration && chat.isCancelling)
        await engine.drain(); await cancelling.value; await secondCancellation.value
        #expect(!chat.isRunning && !chat.isCancelling && !chat.canStopGeneration)
        #expect(chat.selectedSession?.attempts.first?.status == .partial)
        #expect(chat.selectedSession?.attempts.first?.rawText.contains("第11段") == true)
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func emptyConversationRealViewFixture() async throws {
        let (chat, model, store, root) = try await fixture(ChatState())
        #expect(chat.selectedSession == nil)
        let layout = renderFixture(chat, model: model, width: 1080, inspector: true) { host in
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

    @Test func longMarkdownRealViewFixture() async throws {
        let source = "# 长回答\n\n| A | B |\n|---|---|\n" +
            String(repeating: "| 中文段落 | `code` 和 **强调** |\n", count: 80)
        var session = try answeredSession(raw: source, status: .completed)
        session.attempts[0].response = .init(rawText: source, finalText: source, finishReason: .stop)
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        #expect(chat.selectedPath.count == 2)
        let layout = renderFixture(chat, model: model, width: 900)
        #expect(horizontallyInside(layout["topbar"], width: 900))
        #expect(horizontallyInside(layout["transcript"], width: 900))
        #expect(horizontallyInside(layout["composer"], width: 900))
        #expect(layout["message-\(session.messages[1].id.uuidString)"] != nil)
        #expect(layout["attempt-status-\(session.attempts[0].id.uuidString)"] == nil)
        #expect(layout["composer"]!.minY >= layout["transcript"]!.maxY - 1)
        try await close(store, root: root)
    }

    @Test func switchingEditedBranchBackToLongCodeKeepsViewResponsive() async throws {
        let code = (1...45).map { "let sample\($0) = \"历史代码 row \($0)\"" }.joined(separator: "\n")
        let source = "# Historical code\n\nSynthetic review content.\n\n```swift\n" + code + "\n```\n\nEnd of the historical answer."
        var session = try answeredSession(raw: source, status: .completed)
        session.attempts[0].response = .init(rawText: source, finalText: source, finishReason: .stop)
        let laterUser = ChatMessage(parentID: session.selectedLeafID, role: .user, text: "Later question")
        let laterAnswer = ChatMessage(parentID: laterUser.id, role: .assistant, text: "", attemptID: UUID())
        var laterAttempt = attempt(sessionID: session.id, user: laterUser, assistant: laterAnswer,
            status: .completed, raw: "Short answer", node: try node())
        laterAttempt.response = .init(rawText: "Short answer", finalText: "Short answer", finishReason: .stop)
        session.messages += [laterUser, laterAnswer]
        session.attempts.append(laterAttempt)
        session.selectedLeafID = laterAnswer.id
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        let edited = try chat.editUserMessage(session.messages[0].id, text: "Edited historical question", sessionID: session.id)
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
            onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {})
            .observingLayout { rectangles[$0] = $1 })
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 80, y: 80, width: 1080, height: 612),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle(_ target: UUID) async throws {
            try await waitForTestState(.seconds(1)) {
                host.layoutSubtreeIfNeeded()
                guard let box = rectangles["transcript"], box.height > 0,
                      let current = model.readingState(for: chat).markers?.capture(sessionID: session.id, path: [target]),
                      current.messageID == target else { return false }
                return current.offset <= 1 && current.height - current.offset <= box.height + 1
            }
        }
        try await settle(edited)
        let viewportHeight = try #require(rectangles["transcript"]).height
        func expectVisible(_ target: UUID) throws {
            // Preferences need not emit again when a retained row has the same
            // frame. Read the mounted marker's current geometry instead.
            let measured = model.readingState(for: chat).markers?.capture(sessionID: session.id, path: [target])
            let point = try #require(measured)
            #expect(chat.selectedSession?.selectedLeafID == target && point.messageID == target)
            #expect(point.offset <= 1 && point.height - point.offset <= (rectangles["transcript"]?.height ?? viewportHeight) + 1)
        }
        try expectVisible(edited)
        for target in [laterAnswer.id, edited, laterAnswer.id] {
            try chat.selectLeaf(target, sessionID: session.id)
            try await settle(target); try expectVisible(target)
        }
        #expect(chat.selectedSession?.attempts == session.attempts)
        #expect(chat.selectedSession?.messages.count == 5)
        try await chat.flush()
        try await close(store, root: root)
    }

    @Test(.serialized, arguments: [false, true])
    func completedThoughtKeepsAnswerOrEarlierReadingPosition(readingHistory: Bool) async throws {
        var session = ChatSession(title: "Thought transition")
        session.configuration = try node()
        session.draft = "Design a poster"
        for index in 0..<2 {
            session.messages.append(.init(parentID: session.messages.last?.id,
                role: index == 0 ? .user : .assistant, text: String(repeating: "Earlier line \(index).\n", count: 18),
                importedSource: .init(format: ChatInterchange.sourceFormat, version: ChatInterchange.sourceVersion,
                    sourceSHA256: String(repeating: "a", count: 64), sourceIndex: index)))
        }
        session.selectedLeafID = session.messages.last?.id
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let engine = ChatPresentationGatedStreamEngine()
        let (chat, model, store, root) = try await fixture(state, engine: engine)
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
            onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {}, initiallyFollowsBottom: !readingHistory)
            .observingLayout { rectangles[$0] = $1 })
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 1080, height: 612),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async throws {
            for _ in 0..<25 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        try await settle()
        try await chat.send(sessionID: session.id)
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions != 0 }
        let thought = String(repeating: "先看画面再考虑标题。", count: 600)
        let answer = "First answer line\n" + String(repeating: "A night sky over a reading club.\n", count: 40)
        await engine.think(thought)
        try await settle()
        #expect(chat.thoughtPreview.text == thought)
        let leaf = try #require(chat.selectedSession?.selectedLeafID)
        let earlier = "message-\(session.messages[0].id.uuidString)"
        func frame(_ name: String) throws -> CGFloat {
            host.layoutSubtreeIfNeeded()
            if let path = ProcessInfo.processInfo.environment["D_CHAT_PRESENTATION_EVIDENCE"],
               ProcessInfo.processInfo.environment["D_START02_CAPTURE_WINDOW"] == "1" {
                window.displayIfNeeded()
                CATransaction.flush()
                let capture = Process()
                capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l\(window.windowNumber)",
                    path + "/thought-\(readingHistory)-\(name).png"]
                try capture.run()
                capture.waitUntilExit()
                #expect(capture.terminationStatus == 0)
            }
            let viewport = try #require(rectangles["transcript"])
            let target = readingHistory ? earlier : "original-version-\(leaf.uuidString)"
            let row = try #require(rectangles[target])
            print("THOUGHT_FRAME \(readingHistory) \(name) row \(row) viewport \(viewport)")
            #expect(row.intersects(viewport))
            if !readingHistory && name != "before" {
                #expect(row.minY >= viewport.minY - 1 && row.minY < viewport.maxY - 12)
            }
            return row.minY
        }
        let before = try frame("before")
        await engine.drain(response: .init(rawText: thought + "</think>" + answer,
            reasoningText: thought, finalText: answer, finishReason: .stop))
        await chat.waitForCompletion()
        let start = ContinuousClock.now
        let first = try frame("first")
        try await Task.sleep(until: start + .milliseconds(500), clock: .continuous)
        let later = try frame("settled")
        if readingHistory { #expect(abs(first - before) < 1 && abs(later - before) < 1) }
        window.orderOut(nil)
        window.contentView = nil
        try await chat.flush()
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
        let engine = ChatPresentationGatedStreamEngine()
        let (chat, model, store, root) = try await fixture(state, engine: engine)
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
            onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {})
            .observingLayout { rectangles[$0] = $1 })
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 1080, height: 612),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; HostingControlClick.presentKeyWindow(window)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async throws {
            for _ in 0..<25 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        try await settle()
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
                func scroll(_ view: NSView) -> NSScrollView? {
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
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func streamedMarkdownKeepsTailAfterParsingAndResize() async throws {
        var session = ChatSession(title: "Bottom follow fixture")
        session.configuration = try node(); session.draft = "Render the table"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let engine = ChatPresentationGatedStreamEngine()
        let (chat, model, store, root) = try await fixture(state, engine: engine)
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
            onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {})
            .observingLayout { rectangles[$0] = $1 })
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 1080, height: 612),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async throws {
            for _ in 0..<25 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        try await settle()
        try await chat.send(sessionID: session.id)
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions != 0 }
        let source = "# Rendered table\n\n| Left | Right |\n|---|---|\n" +
            String(repeating: "| A fairly long cell with Unicode 中文 | Another fairly long cell value |\n", count: 60) + "\nEnd of the answer."
        await engine.emit(source)
        try await settle()
        let leaf = try #require(chat.selectedSession?.selectedLeafID)
        func expectTail(_ phase: String) throws {
            let row = try #require(rectangles["message-\(leaf.uuidString)"])
            let viewport = try #require(rectangles["transcript"])
            print("TAIL table", phase, "gap", viewport.maxY - row.maxY, "row", row, "viewport", viewport)
            #expect(row.maxY <= viewport.maxY + 1 && row.maxY >= viewport.maxY - 24, "\(phase) must keep the last row at the bottom")
        }
        try expectTail("stream")
        await engine.drain(response: .init(rawText: source, finalText: source, finishReason: .stop))
        await chat.waitForCompletion()
        try await settle(); try expectTail("rendered")
        window.setContentSize(.init(width: 900, height: 612))
        try await settle(); try expectTail("resized")
        #expect(await engine.submissions == 1)
        #expect(chat.selectedSession?.attempts.first?.response?.finalText == source)
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func streamingMessageRealViewFixture() async throws {
        var session = ChatSession(title: "流式回答")
        session.configuration = try node()
        session.draft = "请流式回答"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let engine = ChatPresentationStreamEngine()
        let (chat, model, store, root) = try await fixture(state, engine: engine)
        try await chat.send(sessionID: session.id)
        try await waitForTestState(.milliseconds(300), poll: .milliseconds(10)) { chat.selectedSession?.attempts.first?.rawText.isEmpty == false }
        #expect(chat.selectedSession?.attempts.first?.status == .running)
        #expect(chat.selectedSession?.attempts.first?.rawText.isEmpty == false)
        let layout = renderFixture(chat, model: model, width: 620, scrolledUp: true)
        #expect(horizontallyInside(layout["transcript"], width: 620))
        #expect(horizontallyInside(layout["bottom-button"], width: 620))
        if let attemptID = chat.selectedSession?.attempts.first?.id {
            #expect(layout["attempt-status-\(attemptID.uuidString)"] != nil)
        }
        #expect(!ChatScrollPosition.followsBottom(
            previous: .init(offset: 200, distanceToBottom: 800),
            current: .init(offset: 200, distanceToBottom: 900), wasFollowing: false))
        await engine.release()
        await chat.waitForCompletion()
        try await close(store, root: root)
    }

    @Test func attachmentMessageRealViewFixture() async throws {
        let (chat, model, store, root) = try await fixture(ChatState(), prepare: { store in
            let published = try await store.publishWorkflowAsset(data: chatFixturePNG, mediaType: "image/png",
                metadata: .init(width: 1, height: 1), name: "草图.png", operationID: "d.asset.import")
            let attachment = ChatAttachment(name: "草图.png", reference: published.record.reference)
            var session = ChatSession(title: "附件与检查器")
            session.messages = [ChatMessage(parentID: nil, role: .user, text: "请看这张图", attachments: [attachment])]
            session.selectedLeafID = session.messages[0].id
            session.attachments = [attachment]
            var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
            return state
        })
        #expect(chat.selectedSession?.attachments.count == 1)
        let layout = renderFixture(chat, model: model, width: 1_300, inspector: true, preparation: "assets")
        #expect(horizontallyInside(layout["inspector-pane"], width: 1_300))
        #expect(layout["inspector-pane"]?.width == 288)
        #expect(horizontallyInside(layout["composer"], width: 1_300))
        if let attachmentID = chat.selectedSession?.attachments.first?.id {
            #expect(layout["attachment-\(attachmentID.uuidString)"] != nil)
        }
        try await close(store, root: root)
    }

    @Test func narrowPartialMessageRealViewFixture() async throws {
        var session = try answeredSession(raw: "已保留的部分回答", status: .partial)
        session.attempts[0].issue = "保存失败；回答仍保留"
        let sibling = ChatMessage(parentID: nil, role: .user, text: "修改后的提问")
        session.messages.append(sibling)
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        #expect(chat.selectedSession?.attempts.first?.issue == "保存失败；回答仍保留")
        #expect(chat.selectedSession?.messages.count == 3)
        let layout = renderFixture(chat, model: model, width: 1080) { host in
            let pane = descendants(host).first { $0.accessibilityIdentifier() == "chat-sessions-host" }
            #expect(pane != nil && pane?.isHiddenOrHasHiddenAncestor == false)
        }
        #expect(horizontallyInside(layout["transcript"], width: 1080))
        #expect(horizontallyInside(layout["composer"], width: 1080))
        #expect(layout["attempt-status-\(session.attempts[0].id.uuidString)"] != nil)
        let messageID = session.messages[0].id.uuidString
        let bubble = try #require(layout["glass-chat-message-\(messageID)"])
        let tools = try #require(layout["glass-chat-tools-\(messageID)"])
        let menu = try #require(layout["message-menu-\(messageID)"])
        #expect(abs(bubble.height - 36) < 1)
        #expect(abs(tools.height - 30) < 1)
        #expect(abs(menu.height - 24) < 1)
        #expect(abs(tools.minY - bubble.maxY - 6) < 1)
        #expect(ChatPresentationText.branchSummary(sibling, you: "你", assistant: "助手") == "修改后的提问")
        try await close(store, root: root)
    }

    @Test func mediumWindowInspectorDoesNotCoverPrimaryActions() async throws {
        var session = try answeredSession(raw: "Keep the original answer", status: .completed)
        session.draft = "Unsent 中文 👩🏽‍🎨"
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        let layout = renderFixture(chat, model: model, width: 1_057, inspector: true)
        let inspector = try #require(layout["inspector-pane"])
        for key in ["composer-send", "change-model", "paths"] {
            let control = try #require(layout[key])
            #expect(horizontallyInside(control, width: 1_057))
            #expect(!control.intersects(inspector), "\(key) must remain outside the inspector")
        }
        #expect(chat.selectedSession?.draft == session.draft)
        try await close(store, root: root)
    }

    fileprivate func answeredSession(raw: String, status: ChatAttempt.Status) throws -> ChatSession {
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

    @Test func literalSourceRemainsAvailableDuringStreamingAndParseDelay() async {
        let final = "# Answer\n\n| A | B |\n|---|---|\n| 1 | 2 |"
        let original = "<think>reasoning</think>\n" + final
        #expect(ChatMarkdownPresentation.literalText(rendered: final, raw: original, streaming: true,
            showingRaw: false, parsed: nil, document: nil) == final)
        #expect(ChatMarkdownPresentation.literalText(rendered: final, raw: original, streaming: false,
            showingRaw: false, parsed: nil, document: nil) == final)
        let document = await ChatMarkdownPresentation.parse(final)
        #expect(ChatMarkdownPresentation.literalText(rendered: final, raw: original, streaming: false,
            showingRaw: true, parsed: final, document: document) == original)
        #expect(ChatMarkdownPresentation.literalText(rendered: final, raw: original, streaming: false,
            showingRaw: false, parsed: final, document: document) == nil)
    }

    @Test func emptyHTMLRenderFallsBackToLiteralWhileMarkdownRenders() async {
        let html = "<div>保留这段回答</div>"
        let empty = await ChatMarkdownPresentation.parse(html)
        #expect(empty == .empty)
        #expect(ChatMarkdownPresentation.literalText(rendered: html, raw: html, streaming: false,
            showingRaw: false, parsed: html, document: empty) == html)

        let markdown = "# 回答\n\n正常 Markdown"
        let rendered = await ChatMarkdownPresentation.parse(markdown)
        #expect(rendered != .empty)
        #expect(ChatMarkdownPresentation.literalText(rendered: markdown, raw: markdown, streaming: false,
            showingRaw: false, parsed: markdown, document: rendered) == nil)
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

    @Test func markdownLinksRequireConfirmationAndCannotLoadImages() async {
        #expect(!ChatMarkdownPresentation.config.imageConfig.enabled)
        var proposed: [URL] = []
        let action = OpenURLAction { url in
            ChatMarkdownPresentation.requestURL(url) { proposed.append($0) }
        }
        for address in ["file:///tmp/private.txt", "javascript:alert(1)", "data:text/plain,secret",
                        "d://execute", "https://user:secret@example.invalid/", "/relative"] {
            let accepted = await withCheckedContinuation { continuation in
                action(URL(string: address)!) { continuation.resume(returning: $0) }
            }
            #expect(!accepted)
        }
        #expect(proposed.isEmpty)
        let safe = URL(string: "https://example.invalid/model?input=hello#section")!
        let handled = await withCheckedContinuation { continuation in
            action(safe) { continuation.resume(returning: $0) }
        }
        #expect(handled)
        #expect(proposed == [safe]) // Handled by confirmation; no browser is called here.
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

    @Test func narrowRenameAndPreviewWaitForPanelDismissal() {
        enum Detail: String, Identifiable {
            case rename, preview
            var id: Self { self }
        }
        var sheets = ChatSheetQueue<Detail>()
        sheets.openNarrow(.sessions)
        sheets.present(.rename)
        #expect(sheets.narrowPanel == nil && sheets.detail == nil)
        #expect(sheets.narrowSheetVisible)
        #expect(sheets.pendingDetail == .rename)
        sheets.didDismissNarrowPanel()
        #expect(sheets.detail == .rename && sheets.pendingDetail == nil && !sheets.narrowSheetVisible)
        sheets.detail = nil
        sheets.openNarrow(.inspector)
        sheets.present(.preview)
        #expect(sheets.narrowPanel == nil && sheets.detail == nil)
        #expect(sheets.narrowSheetVisible)
        sheets.didDismissNarrowPanel()
        #expect(sheets.detail == .preview && sheets.pendingDetail == nil && !sheets.narrowSheetVisible)
    }

    @Test func accessibilityReadingMovementDoesNotConfuseContentGrowthOrTailClamping() {
        let tail = ChatScrollPosition(offset: 600, distanceToBottom: 0)
        #expect(!ChatScrollPosition.movedUpToRead(previous: tail, current: .init(offset: 600, distanceToBottom: 400)))
        #expect(ChatScrollPosition.movedUpToRead(previous: tail, current: .init(offset: 300, distanceToBottom: 300)))
        #expect(!ChatScrollPosition.movedUpToRead(previous: tail, current: .init(offset: 300, distanceToBottom: 700)))
        #expect(!ChatScrollPosition.movedUpToRead(previous: tail, current: .init(offset: 300, distanceToBottom: 0)))
    }

    @Test func streamingGrowthDoesNotOverrideUserScrollPosition() {
        let atBottom = ChatScrollPosition(offset: 600, distanceToBottom: 0)
        let grewWithoutScrolling = ChatScrollPosition(offset: 600, distanceToBottom: 400)
        #expect(ChatScrollPosition.followsBottom(previous: atBottom, current: grewWithoutScrolling,
            wasFollowing: true))
        let scrolledUp = ChatScrollPosition(offset: 350, distanceToBottom: 650)
        #expect(!ChatScrollPosition.followsBottom(previous: grewWithoutScrolling, current: scrolledUp,
            wasFollowing: true))
        let grewAgain = ChatScrollPosition(offset: 350, distanceToBottom: 900)
        #expect(!ChatScrollPosition.followsBottom(previous: scrolledUp, current: grewAgain,
            wasFollowing: false))
        let returnedToBottom = ChatScrollPosition(offset: 1_250, distanceToBottom: 0)
        #expect(ChatScrollPosition.followsBottom(previous: grewAgain, current: returnedToBottom,
            wasFollowing: false))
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
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }
        settle()
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first {
            $0.accessibilityIdentifier() == "chat-system-\(session.id.uuidString)"
        })
        #expect(window.makeFirstResponder(editor))
        editor.setMarkedText("pinyin", selectedRange: .init(location: 6, length: 0),
                             replacementRange: .init(location: NSNotFound, length: 0))
        for width: CGFloat in [1290, 1273, 1057, 1000, 993, 1300] {
            window.setContentSize(.init(width: width, height: 700))
            settle()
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

    @Test func offscreenNativeWindowResizeFocusControl() {
        let editor = NSTextView(frame: .init(x: 0, y: 0, width: 1300, height: 700))
        editor.autoresizingMask = [.width, .height]
        let window = NSWindow(contentRect: editor.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = editor
        defer { window.close() }
        #expect(window.makeFirstResponder(editor))
        editor.setMarkedText("pinyin", selectedRange: .init(location: 6, length: 0),
                             replacementRange: .init(location: NSNotFound, length: 0))
        for width: CGFloat in [1273, 1000, 1300] {
            window.setContentSize(.init(width: width, height: 700))
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            #expect(editor.hasMarkedText() && window.firstResponder === editor)
        }
    }

    @Test func paneResizeKeepsNativeEditorAndExplicitHidingReleasesInput() async throws {
        func pane(_ visible: Bool) -> some View {
            RetainedContentHost(content: NativeTextEditor(value: "", editEpoch: 0,
                isEditable: true, accessibilityIdentifier: "pane-editor", onEdit: { _ in }),
                visible: visible, identifier: "pane-host")
        }
        let host = NSHostingView(rootView: pane(true))
        host.frame = .init(x: 0, y: 0, width: 320, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            // Visibility is committed after the current SwiftUI update stack.
            // Yield the main actor instead of nesting a run loop inside its job.
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first)
        #expect(window.makeFirstResponder(editor))
        editor.setMarkedText("pinyin", selectedRange: .init(location: 6, length: 0),
                             replacementRange: .init(location: NSNotFound, length: 0))
        host.frame.size.width = 240
        host.rootView = pane(true)
        try await settle()
        #expect(descendants(host).contains { $0 === editor })
        #expect(editor.hasMarkedText() && window.firstResponder === editor)
        host.rootView = pane(false)
        try await settle()
        #expect(editor.isHiddenOrHasHiddenAncestor)
        #expect(window.firstResponder !== editor)
        host.rootView = pane(true)
        try await settle()
        #expect(descendants(host).contains { $0 === editor })
        #expect(!editor.isHiddenOrHasHiddenAncestor)
        #expect(window.firstResponder !== editor)
    }

    @Test func readingSnapshotOutlivesViewStateButNotOwnerOrPath() throws {
        let owner = NSObject(), otherOwner = NSObject()
        let state = ChatReadingStateStore()
        var session = try answeredSession(raw: "Stable answer", status: .completed)
        let message = try #require(session.messages.last)
        var point = ChatReadingPoint(messageID: message.id, offset: 503, width: 600, height: 3600)
        point.leafID = session.selectedLeafID; point.outputBytes = session.attempts[0].rawText.utf8.count
        point.revisionID = session.selectedAnswer(messageID: message.id)?.revisionID
        state.bind(owner)
        state[session.id] = .init(followsBottom: false, hasNewContent: false,
            anchor: message.id, readingPoint: point, leafID: session.selectedLeafID)
        // Recreated presentation resolves the longer-lived snapshot, not a new empty dictionary.
        #expect(state.state(for: session, owner: owner)?.readingPoint?.offset == 503)
        #expect(state.state(for: ChatSession(), owner: owner) == nil)
        var branch = session; branch.selectedLeafID = session.messages.first?.id
        #expect(state.state(for: branch, owner: owner) == nil)
        session.attempts[0].rawText += " new output"
        #expect(state.state(for: session, owner: owner)?.readingPoint == nil)
        #expect(state.state(for: session, owner: owner)?.followsBottom == false)
        // Same persisted IDs in a different controller/Store must not share UI state.
        #expect(state.state(for: session, owner: otherOwner) == nil)
        #expect(state[session.id] == nil)
        state[session.id] = .init(followsBottom: true, hasNewContent: false,
            anchor: message.id, readingPoint: nil, leafID: session.selectedLeafID)
        #expect(state.state(for: session, owner: otherOwner)?.followsBottom == true)
        state.reset()
        #expect(state[session.id] == nil)
        weak var released: NSObject?
        do {
            let temporary = NSObject(); released = temporary; state.bind(temporary)
            state[session.id] = .init(followsBottom: false, hasNewContent: false,
                anchor: nil, readingPoint: nil, leafID: session.selectedLeafID)
        }
        #expect(released == nil && state[session.id] == nil)
    }

    @Test func readingPointRejectsChangedPathRevisionAndOutput() throws {
        var session = try answeredSession(raw: "Original saved answer", status: .completed)
        let message = try #require(session.messages.last)
        var point = ChatReadingPoint(messageID: message.id, offset: 500, width: 600, height: 3600)
        point.leafID = session.selectedLeafID
        point.revisionID = session.selectedAnswer(messageID: message.id)?.revisionID
        point.outputBytes = session.attempts[0].rawText.utf8.count
        #expect(point.matches(session))
        var otherPoint = point; otherPoint.revisionID = UUID()
        #expect(!otherPoint.matches(session))
        otherPoint = point; otherPoint.leafID = UUID()
        #expect(!otherPoint.matches(session))
        session.attempts[0].rawText += " More output"
        #expect(!point.matches(session))
    }

    @Test func branchesUseReadableTextAndEmptyFallback() {
        let root = ChatMessage(parentID: nil, role: .user,
            text: "第一段\n第二段，有足够长的摘要内容用于验证菜单裁剪不会暴露 UUID。")
        let empty = ChatMessage(parentID: root.id, role: .assistant, text: "  \n ")
        let summary = ChatPresentationText.branchSummary(root, you: "你", assistant: "助手")
        #expect(summary.hasPrefix("第一段 第二段"))
        #expect(summary.count <= 44)
        #expect(!summary.contains(root.id.uuidString))
        #expect(ChatPresentationText.branchSummary(empty, you: "你", assistant: "助手") == "助手")
    }
}

// XCTest owns the AppKit event loop; Swift Testing may exit during native tracking.
@MainActor final class ChatDynamicBottomHostingTests: XCTestCase {
    func testReadingMarkerPreservesTwoInternalPositions() throws {
        // Component geometry only. Real session navigation is an ordinary-App gate.
        final class FlippedDocument: NSView { override var isFlipped: Bool { true } }
        let document = FlippedDocument(frame: .init(x: 0, y: 0, width: 600, height: 4000))
        let marker = NSView(frame: .init(x: 0, y: 80, width: 600, height: 3600))
        document.addSubview(marker)
        let scroll = NSScrollView(frame: .init(x: 0, y: 0, width: 600, height: 500))
        scroll.documentView = document
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        defer { window.close() }
        let owner = ChatReadingMarkers(), sessionID = UUID(), messageID = UUID()
        owner.register(marker, messageID: messageID, sessionID: sessionID)
        marker.isHidden = true
        XCTAssertNil(owner.capture(sessionID: sessionID, path: [messageID]))
        marker.isHidden = false
        for target in [CGFloat(500), 1200] {
            scroll.contentView.scroll(to: .init(x: 0, y: target))
            scroll.reflectScrolledClipView(scroll.contentView)
            let point = try XCTUnwrap(owner.capture(sessionID: sessionID, path: [messageID]))
            XCTAssertGreaterThan(point.offset, 100)
            scroll.contentView.scroll(to: .init(x: 0, y: 80))
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertTrue(owner.restore(point, sessionID: sessionID))
            let restored = try XCTUnwrap(owner.capture(sessionID: sessionID, path: [messageID]))
            XCTAssertEqual(restored.offset, point.offset, accuracy: 0.5)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, target, accuracy: 0.5)
            XCTAssertFalse(owner.restore(point, sessionID: UUID()), "Never restore another session's marker")
            marker.frame.size.width = 500
            scroll.contentView.scroll(to: .init(x: 0, y: 80))
            XCTAssertFalse(owner.restore(point, sessionID: sessionID), "A temporary layout mismatch must not consume restoration")
            XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
            marker.frame.size.width = 600
            marker.frame.size.height = 3000
            XCTAssertFalse(owner.restore(point, sessionID: sessionID))
            XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
            marker.frame.size.height = 3600
            XCTAssertTrue(owner.restore(point, sessionID: sessionID))
            XCTAssertEqual(scroll.contentView.bounds.origin.y, target, accuracy: 0.5)
            marker.frame.size.height = 600
            marker.isHidden = true
            XCTAssertFalse(owner.restore(point, sessionID: sessionID, reflow: true))
            marker.isHidden = false
            XCTAssertTrue(owner.restore(point, sessionID: sessionID, reflow: true))
            XCTAssertNotNil(owner.capture(sessionID: sessionID, path: [messageID]))
            marker.frame.size.height = 3600
            let unreachable = ChatReadingPoint(messageID: messageID, offset: 9000, width: point.width, height: point.height)
            XCTAssertFalse(owner.restore(unreachable, sessionID: sessionID), "A clamped scroll is not restoration")
        }
        scroll.contentView.scroll(to: .init(x: 0, y: 1200))
        XCTAssertFalse(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID)).isAligned)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
        let aligned = try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID))
        XCTAssertTrue(aligned.isAligned)
        XCTAssertEqual(aligned.messageSize, marker.frame.size)
        XCTAssertEqual(aligned.viewportSize, scroll.contentView.bounds.size)
        // A selected version can reveal its existing row before the shorter
        // SwiftUI layout virtualizes it; the later pass still confirms geometry.
        scroll.contentView.scroll(to: .init(x: 0, y: 1200))
        XCTAssertFalse(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID,
                                                   layoutIfNeeded: false)).isAligned)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 80, accuracy: 0.5)
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: UUID(), layoutIfNeeded: false))
        // A subsequent layout shift must be observed, not assumed already aligned.
        marker.frame.origin.y += 100
        XCTAssertFalse(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID)).isAligned)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 180, accuracy: 0.5)
        XCTAssertTrue(try XCTUnwrap(owner.alignTop(messageID: messageID, sessionID: sessionID)).isAligned)
        XCTAssertNil(owner.alignTop(messageID: UUID(), sessionID: sessionID))
        // A retained, hidden short-version marker is not an actual scroll target.
        // Do not move the clip or declare success using its stale coordinates.
        scroll.contentView.scroll(to: .init(x: 0, y: 500))
        marker.isHidden = true
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: sessionID, layoutIfNeeded: false))
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: sessionID))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 500, accuracy: 0.5)
        marker.isHidden = false
        document.isHidden = true
        XCTAssertNil(owner.alignTop(messageID: messageID, sessionID: sessionID))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 500, accuracy: 0.5)
        document.isHidden = false
        XCTAssertNotNil(owner.alignTop(messageID: messageID, sessionID: sessionID))
        marker.frame.size.height = 0
        let unavailable = ChatReadingPoint(messageID: messageID, offset: 500, width: 600, height: 3600)
        XCTAssertFalse(owner.restore(unavailable, sessionID: sessionID), "Unlaid-out markers must not consume restoration")
    }

    func testCompletedShortStreamCanJumpPastAdoptedListAndEmptyCancellation() async throws {
        try await exerciseCompletedStream(replay: false)
    }

    func testReplayedSiblingFollowsCompletedStreamWithoutChangingHistory() async throws {
        try await exerciseCompletedStream(replay: true)
    }

    func testReplayedSiblingFollowsNativeListAtCompactHeight() async throws {
        try await exerciseCompletedStream(replay: true, nativeHistory: true)
    }

    func testNativeListAtCompactHeightWithHiddenWorkflowAndParentDependency() async throws {
        try await exerciseCompletedStream(replay: true, nativeHistory: true, hiddenWorkflow: true)
    }

    func testNativeListWithHiddenSharedLibraryProjection() async throws {
        try await exerciseCompletedStream(replay: true, nativeHistory: true,
            hiddenWorkflow: true, sharedLibrary: true)
    }

    func testFirstResponseWithoutInspector() async throws {
        try await exerciseCompletedStream(replay: false, firstTurn: true)
    }

    private func exerciseCompletedStream(replay: Bool, firstTurn: Bool = false, nativeHistory: Bool = false,
                                         hiddenWorkflow: Bool = false, sharedLibrary: Bool = false) async throws {
        let app = NSApplication.shared, previousPolicy = NSApplication.shared.activationPolicy()
        app.setActivationPolicy(.regular)
        defer { app.setActivationPolicy(previousPolicy) }
        let fixture = ChatPresentationTests()
        var modelNode = try fixture.node()
        modelNode.parameters["seed"] = .text("4202")
        var session = ChatSession(title: "Dynamic bottom regression")
        session.configuration = modelNode
        let first = ChatMessage(parentID: nil, role: .user, text: "List reading corner tips")
        let partial = ChatMessage(parentID: first.id, role: .assistant, text: "", attemptID: UUID())
        let second = ChatMessage(parentID: partial.id, role: .user, text: "Give five tips")
        let cancelled = ChatMessage(parentID: second.id, role: .assistant, text: "", attemptID: UUID())
        // Fixed generated list from bottom-reproduced.json (2026-10-05): the
        // final item is short, unlike the earlier equal-length synthetic fixture.
        let nativeList = "1. Maximize vertical space by installing adjustable wall shelves to store books without consuming valuable floor area.\n2. Utilize an ottoman or storage stool to hide spare reading materials while providing a comfortable, plush seat.\n3. Hang a small book ladder on the wall or near a window to display favorite titles at eye level.\n4. Use a floor-to-ceiling bookcase with sliding doors to keep the collection organized and out of sight when not in use.\n5. Repurpose a sturdy box or crate as a movable side table for holding a current read or a cup of tea.\n6. Choose a multi-functional piece of furniture, such as a daybed, that can serve as both a reading chair and guest seating.\n7. Install a pocket organizer system on the inside of a closet door to hold lighter novels or magazines.\n8. Create a designated \"reading nook\" in an alcove or under a staircase using a bench and a single overhead shelf.\n9. Hang a fabric hanging organizer from a rod or hook to display paperbacks and readers in a tiered fashion.\n10. Use under-bed storage bins to stash books you plan to read later, keeping the immediate area clutter-free.\n11. Add a"
        let list = nativeHistory ? nativeList : (1...11).map { "\($0). Use adjustable shelves and comfortable lighting for a small reading corner with books and seating." }.joined(separator: "\n")
        var earlier = fixture.attempt(sessionID: session.id, user: first, assistant: partial,
            status: .partial, raw: list, node: modelNode)
        earlier.response = .init(rawText: list, finalText: list, finishReason: .length)
        var stopped = fixture.attempt(sessionID: session.id, user: second, assistant: cancelled,
            status: .cancelled, raw: "", node: modelNode)
        stopped.issue = "已停止；已接收的文字已保留。"
        session.messages = [first, partial, second, cancelled]; session.attempts = [earlier, stopped]
        let adopted = ChatTextRevision(messageID: partial.id, text: list)
        session.contextChoices = .init()
        session.contextChoices?.revisions = [adopted]; session.contextChoices?.adoptedRevisionIDs = [adopted.id]
        session.selectedLeafID = cancelled.id; session.draft = "Reply only OK."
        if firstTurn {
            session.messages = []; session.attempts = []
            session.selectedLeafID = nil; session.contextChoices = nil
            session.configuration?.parameters["thinking"] = .text("off")
            session.draft = "Suggest three different openings for a film about a lighthouse after the rain."
        }
        var replaySource: ChatAttempt?
        if replay {
            let prompt = ChatMessage(parentID: cancelled.id, role: .user, text: "Reply only OK.")
            let oldAnswer = ChatMessage(parentID: prompt.id, role: .assistant, text: "", attemptID: UUID())
            let messages = #"[{"role":"user","parts":[{"type":"text","text":"Reply only OK."}]}]"#
            var replayNode = modelNode
            replayNode.parameters["messagesJSON"] = .text(messages)
            var old = ChatAttempt(id: oldAnswer.attemptID!, sessionID: session.id,
                userMessageID: prompt.id, assistantMessageID: oldAnswer.id, node: replayNode,
                messagesJSON: messages,
                inputs: [:], systemPrompt: "", status: .completed)
            old.rawText = "OK"
            old.response = .init(rawText: "OK", finalText: "OK", finishReason: .stop)
            session.messages += [prompt, oldAnswer]; session.attempts.append(old)
            session.selectedLeafID = oldAnswer.id
            session.draft = "保留会话草稿 👩🏽‍🎨"
            replaySource = old
        }
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        if nativeHistory {
            state.sessions += [ChatSession(title: "Reading corner lighting"),
                               ChatSession(title: "集中验收"), ChatSession(title: "新对话")]
        }
        let engine = ChatPresentationGatedStreamEngine()
        let (chat, model, store, root) = try await fixture.fixture(state, engine: engine,
            withWorkflowOwner: nativeHistory)
        func closeFixture() async throws {
            if nativeHistory {
                let closed = await model.projectSession.requestClose()
                XCTAssertTrue(closed)
                if closed { try FileManager.default.removeItem(at: root) }
            } else { try await fixture.close(store, root: root) }
        }
        var frames: [String: CGRect] = [:]
        let content = ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}, initialInspectorVisible: !firstTurn,
            initialSettingsVisible: true, initiallyFollowsBottom: firstTurn || replay, initiallyHasNewContent: !firstTurn && !replay)
            .observingLayout { frames[$0] = $1 }
        // This test supplies a fixed viewport, as in the stream/resize tests.
        // Negotiating a second ideal height for the lazy document can leave
        // the clip at its estimated bottom without laying out the last row.
        func fixedViewport<Content: View>(_ content: Content) -> NSView {
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            return host
        }
        let host: NSView
        if nativeHistory {
            host = fixedViewport(ChatBottomCompositionFixture(chat: chat, model: model,
                content: AnyView(content), includesHiddenWorkflow: hiddenWorkflow,
                libraryStore: sharedLibrary ? try SharedLibraryStore() : nil))
        } else { host = fixedViewport(content) }
        host.frame = .init(x: 0, y: 0, width: 1057, height: nativeHistory ? 520 : 640)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        defer { window.close() }
        do {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        if let replaySource {
            try await chat.reproduce(replaySource.id, sessionID: session.id)
        } else {
            try await chat.send(sessionID: session.id)
        }
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions == 1 }
        let startedCount = await engine.submissions
        XCTAssertEqual(startedCount, 1)
        await engine.emit("O")
        try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { chat.selectedSession?.attempts.last?.rawText == "O" }
        _ = try XCTUnwrap(chat.selectedSession?.attempts.last?.rawText == "O" && chat.isRunning ? true : nil,
            "Controlled stream did not expose its in-flight state")
        host.layoutSubtreeIfNeeded()
        print("D_DYNAMIC_BOTTOM", "in-flight O observed, host layout updated")
        let final = firstTurn ? """
        Opening options for the film:

        **Option one** — A lighthouse emerges from a bank of fog. The camera follows the last drops of rain down the glass.

        **Option two** — A gull glides between the light and a small boat. The sea is almost still.

        **Option three** — The beam of light sweeps across a face. A hand opens the window to the harbor.
        """ : "OK"
        if firstTurn {
            await engine.body(final)
            try await Task.sleep(for: .milliseconds(200))
        } else { await engine.emit("K") }
        await engine.drain(response: .init(rawText: final, finalText: final, finishReason: .stop))
        await chat.waitForCompletion()
        XCTAssertTrue(chat.selectedSession?.attempts.last?.status == .completed)
        XCTAssertTrue(chat.selectedSession?.attempts.last?.rawText == final)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        if firstTurn {
            let leaf = try XCTUnwrap(chat.selectedSession?.selectedLeafID)
            for _ in 0..<2 {
                let viewport = try XCTUnwrap(frames["transcript"])
                let row = try XCTUnwrap(frames["glass-chat-message-\(leaf.uuidString)"])
                let body = try XCTUnwrap(frames["original-version-\(leaf.uuidString)"])
                XCTAssertGreaterThan(row.intersection(viewport).height, 12)
                XCTAssertGreaterThan(body.intersection(viewport).height, 50)
                try await Task.sleep(for: .milliseconds(400))
            }
            try await closeFixture()
            return
        }
        let viewportBefore = try XCTUnwrap(frames["transcript"])
        let scrollCandidates = Self.descendants(host).compactMap { $0 as? NSScrollView }.filter {
            let frame = host.convert($0.bounds, from: $0)
            return abs(frame.minX - viewportBefore.minX) < 4 && abs(frame.minY - viewportBefore.minY) < 4
                && abs(frame.width - viewportBefore.width) < 4 && abs(frame.height - viewportBefore.height) < 4
                && !$0.isHiddenOrHasHiddenAncestor
        }
        if scrollCandidates.count != 1 {
            print("D_SCROLL_MATCH viewport", viewportBefore, "host", host.bounds)
            for candidate in Self.descendants(host).compactMap({ $0 as? NSScrollView }) {
                print("D_SCROLL_MATCH candidate", host.convert(candidate.bounds, from: candidate), "hidden", candidate.isHiddenOrHasHiddenAncestor)
            }
        }
        let scroll = try XCTUnwrap(scrollCandidates.count == 1 ? scrollCandidates.first : nil,
            "Transcript scroll view must be unique, found \(scrollCandidates.count)")
        if replay {
            func distanceToBottom() -> CGFloat {
                (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.minY
                    - scroll.contentView.bounds.height
            }
            try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { distanceToBottom() <= 28 }
            guard distanceToBottom() <= 28 else {
                throw DIssue("Replay fixture did not follow its completed sibling to the bottom: \(distanceToBottom())")
            }
            print("D_DYNAMIC_BOTTOM", "replay followed completed sibling", distanceToBottom())
            XCTAssertEqual(chat.selectedSession?.messages.count, 7)
            XCTAssertEqual(chat.selectedSession?.attempts.last?.replayedAttemptID, replaySource?.id)
            XCTAssertEqual(chat.selectedSession?.draft, session.draft)
            XCTAssertEqual(chat.selectedSession?.attempts.dropLast(), session.attempts[...])
            // The former direct scrollWheel helper did not move this host.
            // Real wheel/leave-bottom/session/search behavior is covered by the
            // ordinary-App procedure referenced in CHAT_FEATURE_LEDGER. Here
            // verify automatic following of a real controller replay; the
            // non-following case below independently exercises explicit Bottom.
        }
        let beforeOffset = scroll.contentView.bounds.minY
        let beforeDistance = try XCTUnwrap(scroll.documentView).frame.height
            - beforeOffset - scroll.contentView.bounds.height
        if !replay {
            guard app.isActive && window.isKeyWindow else {
                throw XCTSkip("The test process could not become the active key-window owner; no pointer result is claimed")
            }
            XCTAssertGreaterThan(beforeDistance, 28, "Fixture must actually start away from Bottom")
            let rect = try XCTUnwrap(frames["bottom-button"])
            let target = NSAccessibilityElement()
            target.setAccessibilityIdentifier("chat-bottom-button")
            target.setAccessibilityFrame(window.convertToScreen(host.convert(rect, to: nil)))
            print("D_DYNAMIC_BOTTOM", "before click", rect, "offset", beforeOffset, "distance", beforeDistance)
            _ = try XCTUnwrap(HostingControlClick.send(to: target, in: host) ? true : nil,
                "Bottom event not delivered")
            print("D_DYNAMIC_BOTTOM", "click returned")
        }
        try await Task.sleep(for: .milliseconds(600))
        // Sample a stable final layout, not independently cached rectangles from
        // either side of an actor suspension. Never select the smallest distance.
        var previousSample: [CGRect] = []
        var stableSamples = 0
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            let id = try XCTUnwrap(chat.selectedSession?.messages.last?.id)
            let sample = [try XCTUnwrap(frames["message-" + id.uuidString]),
                          try XCTUnwrap(frames["transcript"]), scroll.contentView.bounds]
            stableSamples = sample == previousSample ? stableSamples + 1 : 0
            previousSample = sample
            if stableSamples >= 2 { break }
        }
        XCTAssertGreaterThanOrEqual(stableSamples, 2, "Final geometry must settle before checking the unchanged bottom requirement")
        let finalCount = await engine.submissions
        XCTAssertEqual(finalCount, 1)
        XCTAssertTrue(chat.selectedSession?.attempts.prefix(2) == [earlier, stopped][...])
        XCTAssertTrue(chat.selectedSession?.contextChoices?.adopted[partial.id] == list)
        let finalID = try XCTUnwrap(chat.selectedSession?.messages.last?.id)
        let finalRect = try XCTUnwrap(frames["message-" + finalID.uuidString])
        let viewport = try XCTUnwrap(frames["transcript"])
        XCTAssertTrue(finalRect.intersects(viewport), "Completed answer must be visible after following or Bottom")
        let afterOffset = scroll.contentView.bounds.minY
        let afterDistance = try XCTUnwrap(scroll.documentView).frame.height
            - afterOffset - scroll.contentView.bounds.height
        print("D_DYNAMIC_BOTTOM", "final offset", afterOffset, "distance", afterDistance,
              "last", finalRect, "viewport", viewport, "document", scroll.documentView!.frame,
              "clip", scroll.contentView.bounds, "documentRect", scroll.contentView.documentRect)
        if !replay { XCTAssertGreaterThan(afterOffset, beforeOffset) }
        // LazyVStack's native document height remains an estimate (the fixed
        // fixture reports 287.5 spare points while the actual last row is exactly
        // bottom-aligned). Assert the visible last row in the same coordinate
        // space instead of treating that estimate as laid-out content.
        XCTAssertLessThanOrEqual(abs(viewport.maxY - finalRect.maxY), 28,
            "The last answer's bottom must reach the transcript viewport")
        } catch {
            await engine.drain()
            await chat.waitForCompletion()
            try? await chat.flush()
            try? await closeFixture()
            throw error
        }
        try await chat.flush(); try await closeFixture()
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}

// This comparison changes one hosting boundary only. It is not a replacement
// App or a native acceptance gate: both sides use the same controlled stream.
@MainActor private struct ChatBottomCompositionFixture: View {
    let chat: ChatController
    let model: WorkbenchModel
    let content: AnyView
    let includesHiddenWorkflow: Bool
    let libraryStore: SharedLibraryStore?
    private let libraryState = SharedLibraryBrowserState()
    private var libraryEntries: [SharedLibraryBrowserEntry] {
        SharedLibraryProjection.entries(models: model.projectSession.explicitModelChoices,
            readiness: model.projectSession.explicitModelReadiness,
            tools: model.projectSession.workflow?.tools ?? [],
            projects: model.manifest.map { [$0] } ?? [], language: nil)
    }
    private let tags = ModelNodeTagStore()
    var body: some View {
        if includesHiddenWorkflow {
            ZStack {
                content
                RetainedContentHost(content: WorkflowHostView(model: model, nodeTags: tags, libraryContent: libraryStore.map { store in
                    { _, _, close in AnyView(SharedLibraryBrowser(entries: libraryEntries, store: store,
                        compact: true, state: libraryState,
                        onUse: { _ in XCTFail("Hidden library must not execute") },
                        onAdd: { _ in XCTFail("Hidden library must not add") },
                        onPreview: { _ in XCTFail("Hidden library must not preview") },
                        onPrepare: { _ in XCTFail("Hidden library must not prepare") },
                        onImport: { XCTFail("Hidden library must not import") }, onClose: close)) }
                }), visible: false, identifier: "workflow-retained-surface",
                    fallbackSize: CGSize(width: 760, height: 500))
                    .accessibilityHidden(true)
            }
            .onChange(of: chat.selectedSession?.configuration?.parameters["modelID"]?.string) { _, _ in }
        } else { content }
    }
}

extension ChatPresentationTests {
    @Test func answerSourcesRenderFrozenAttachmentsIncludingRecordedOriginals() async throws {
        let ownerID=UUID(),oldUserID=UUID(),oldAnswerID=UUID(),oldAttemptID=UUID(),newUserID=UUID(),newAnswerID=UUID(),newAttemptID=UUID()
        let oldMaterialID=UUID(),originalID=UUID(),latestMaterialID=UUID(),draftMaterialID=UUID()
        let configuration=try node(),engine=ChatPresentationGatedStreamEngine()
        let (chat,model,store,root)=try await fixture(ChatState(),engine:engine,prepare:{ store in
            func material(_ id:UUID,_ name:String,original:Bool=false) async throws -> ChatAttachment {
                let saved=try await store.publishWorkflowAsset(data:Data(name.utf8),mediaType:"text/plain",name:name,operationID:"d.asset.import")
                return .init(id:id,name:name,reference:saved.record.reference,textSnapshot:name,sourceOnly:original ? true:nil)
            }
            let oldMaterial=try await material(oldMaterialID,"Old material"), original=try await material(originalID,"Recorded quotation",original:true)
            let latest=try await material(latestMaterialID,"Latest material"),draft=try await material(draftMaterialID,"Unsent material")
            let oldUser=ChatMessage(id:oldUserID,parentID:nil,role:.user,text:"Old question",attachments:[oldMaterial,original])
            let oldAnswer=ChatMessage(id:oldAnswerID,parentID:oldUserID,role:.assistant,text:"",attemptID:oldAttemptID)
            let newUser=ChatMessage(id:newUserID,parentID:oldAnswerID,role:.user,text:"New question",attachments:[latest])
            let newAnswer=ChatMessage(id:newAnswerID,parentID:newUserID,role:.assistant,text:"",attemptID:newAttemptID)
            var session=ChatSession(id:ownerID,title:"Frozen sources");session.configuration=configuration
            session.messages=[oldUser,oldAnswer,newUser,newAnswer]
            session.attempts=[attempt(sessionID:ownerID,user:oldUser,assistant:oldAnswer,status:.completed,raw:"Old answer",node:configuration),attempt(sessionID:ownerID,user:newUser,assistant:newAnswer,status:.completed,raw:"New answer",node:configuration)]
            session.selectedLeafID=newAnswerID;session.draft="Unsent draft";session.attachments=[draft]
            var state=ChatState();state.sessions=[session];state.selectedSessionID=ownerID;return state
        })
        func sourceRows() async throws -> Set<String> {
            var measured=Set<String>()
            let host=NSHostingView(rootView:ChatWorkbenchView(chat:chat,model:model,onChooseModel:{},onSavedAsset:{_ in},onAssetsChanged:{},initialInspectorVisible:true,initialInspectedAttemptID:oldAttemptID).observingLayout { id,rect in
                if id.hasPrefix("attachment-"),rect.width>0,rect.height>0 {measured.insert(id)}
            });host.frame = .init(x:0,y:0,width:1300,height:800)
            for _ in 0..<25 {host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(10))}
            return measured
        }
        let expected=Set([oldMaterialID,originalID].map{"attachment-"+$0.uuidString})
        #expect(try await sourceRows()==expected)
        let messages=chat.selectedSession?.messages,attempts=chat.selectedSession?.attempts
        try chat.updateDraft("Changed unsent draft",sessionID:ownerID);try chat.removeAttachment(draftMaterialID,sessionID:ownerID);try chat.selectLeaf(newUserID,sessionID:ownerID)
        #expect(try await sourceRows()==expected)
        #expect(chat.selectedSession?.messages==messages && chat.selectedSession?.attempts==attempts)
        #expect(await engine.submissions==0);try await chat.flush();try await close(store,root:root)
    }
}

extension ChatPresentationTests {
    @Test func firstChatDraftAdmissionRejectsDuplicateAndOversizeWithoutPartialSession() async throws {
        let (chat, _, store, root) = try await fixture(ChatState())
        let id = UUID()
        try chat.newSession(id: id, initialDraft: "用户原文 👩🏽‍🎨")
        let admitted = chat.state
        #expect(chat.selectedSession?.id == id && chat.selectedSession?.draft == "用户原文 👩🏽‍🎨")
        #expect(throws: (any Error).self) { try chat.newSession(id: id, initialDraft: "wrong") }
        #expect(chat.state == admitted)
        let draft = String(repeating: "x", count: 1_048_577)
        try await chat.setStorageLimit(bytes: 1_048_576)
        let limited = chat.state
        #expect(throws: (any Error).self) { try chat.newSession(initialDraft: draft) }
        #expect(chat.state == limited)
        try await chat.setStorageLimit(bytes: nil)
        try chat.newSession(initialDraft: draft)
        #expect(chat.selectedSession?.draft == draft)
        try await chat.flush(); try await close(store, root: root)
    }

    @Test func actualDualWorkbenchRetainsChatEditorUndoAcrossWorkflowNavigation() async throws {
        let root = fixtureRoot.appendingPathComponent("dual-undo-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: ChatPresentationNoInference(), backendID: "undo.fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: ChatPresentationMemorySettings())
        await project.createProject(at: root.appendingPathComponent("Undo.dproject"))
        let store = try #require(project.currentStore)
        var navigation = QuickCreationState(); navigation.navigation = .init(selected: .text); navigation.textPresentation = .chat
        try await store.saveQuickCreationState(navigation, expectedRevision: 0)
        await project.enableProjectQuick(); await project.openWorkflow()
        do {
            let quick = try #require(project.projectQuick), chat = try #require(project.chat)
            #expect(quick.category == .text && quick.textPresentation == .chat && chat.state.sessions.isEmpty)
            let model = WorkbenchModel(projectSession: project)
            model.chatDisplaySettings = .init(appearanceDirectory: root.appendingPathComponent("Appearance"))
            let library = ModelLibraryModel(library: try await ModelLibrary(stateDirectory: root.appendingPathComponent("models")))
            var navigate: ((DualWorkbenchView.Entry) -> Void)?
            let host = NSHostingView(rootView: DualWorkbenchView(model: model, quickModel: model,
                quick: quick, library: library, nodeTags: ModelNodeTagStore(), metadata: nil)
                .testingInitialEntry(.quick) { navigate = $0 })
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1200, height: 800),
                styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            func descendants(_ v: NSView) -> [NSView] { v.subviews.flatMap { [$0] + descendants($0) } }
            func settle() async throws { for _ in 0..<12 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) } }
            func editor() throws -> NSTextView {
                try #require(descendants(host).compactMap { $0 as? NSTextView }.first {
                    $0.accessibilityIdentifier().hasPrefix("chat-draft-") && !$0.isHiddenOrHasHiddenAncestor
                })
            }
            try await settle()
            let original = try editor(), undo = try #require(original.undoManager)
            let categories = try NativeTabFixture.categories(in: host)
            #expect(categories.isEnabled && categories.selectedSegment == 0)
            // The geometry test drives the visible buttons. Here the same mounted navigation
            // action is used so AppKit's process-wide mouse queue cannot end the package runner.
            let selectMode = try #require(navigate)
            #expect(window.makeFirstResponder(original))
            undo.beginUndoGrouping(); original.insertText("Draft A", replacementRange: .init(location: 0, length: 0)); undo.endUndoGrouping()
            try await settle()
            let sessionA = try #require(chat.state.selectedSessionID)
            #expect(try editor() === original && original.undoManager === undo)
            #expect(undo.canUndo)
            undo.undo()
            try await settle()
            #expect(original.string.isEmpty)
            undo.redo(); try await settle(); #expect(original.string == "Draft A")
            original.setSelectedRange(.init(location: 2, length: 3))
            func pane(_ id: String) throws -> CGRect {
                let view = try #require(descendants(host).first { $0.accessibilityIdentifier() == id })
                return view.convert(view.bounds, to: host)
            }
            let quickPane = try pane("chat-sessions-host")
            let modeFrame = categories.convert(categories.bounds, to: host)
            let paneTop = host.isFlipped ? quickPane.minY : host.bounds.maxY - quickPane.maxY
            // Native bezel insets may change the frame height. The navigation
            // slot stays centered at 26 pt, with the first pane content at 92 pt.
            let modeCenter = host.isFlipped ? modeFrame.midY : host.bounds.maxY - modeFrame.midY
            #expect(abs(modeCenter - WorkbenchDesign.Shell.trafficLightCenterY) <= 1)
            #expect(abs(paneTop - modeCenter - 66) <= 1)
            for _ in 0..<3 {
                selectMode(.workflow); try await settle()
                #expect(original.window === window && original.isHiddenOrHasHiddenAncestor)
                let workflowPane = try pane("canvas-inspector-host")
                #expect(abs(workflowPane.minX - quickPane.minX) <= 1 && abs(workflowPane.minY - quickPane.minY) <= 1)
                #expect(abs(workflowPane.width - quickPane.width) <= 1 && abs(workflowPane.height - quickPane.height) <= 1)
                #expect(try NativeTabFixture.categories(in: host) === categories)
                #expect(categories.convert(categories.bounds, to: host) == modeFrame)
                #expect(!categories.isEnabled)
                try categories.sendTabAction(1)
                #expect(quick.category == .text && chat.selectedSession?.draft == "Draft A")
                #expect(window.firstResponder !== original)
                selectMode(.quick); try await settle()
                #expect(try NativeTabFixture.categories(in: host) === categories)
                #expect(categories.isEnabled && categories.selectedSegment == 0)
                #expect(try editor() === original && original.undoManager === undo)
                #expect(original.selectedRange() == .init(location: 2, length: 3))
            }
            undo.undo(); try await settle(); #expect(original.string.isEmpty && chat.selectedSession?.draft == "")
            undo.redo(); try await settle(); #expect(original.string == "Draft A")
            let sessionB = try chat.newSession(); try await settle()
            let other = try editor(), otherUndo = try #require(other.undoManager)
            #expect(other !== original && otherUndo !== undo)
            otherUndo.beginUndoGrouping(); other.insertText("Draft B", replacementRange: .init(location: 0, length: 0)); otherUndo.endUndoGrouping()
            try await settle(); otherUndo.undo(); try await settle()
            #expect(chat.state.sessions.first(where: { $0.id == sessionA })?.draft == "Draft A")
            #expect(chat.state.sessions.first(where: { $0.id == sessionB })?.draft == "")
            try await chat.flush()
        } catch { await project.closeProject(); throw error }
        await project.closeProject()
        try FileManager.default.removeItem(at: root)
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
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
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
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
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
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier().hasPrefix("quick-field-") })
        let words = window.convertToScreen(editor.convert(editor.bounds, to: nil))
        let notice = try #require(HostingControlClick.control("quick-input-issue", in: host)).frame
        let box = try #require(HostingControlClick.control("quick-composer", in: host)).frame
        #expect(notice.height > 0 && notice.maxY <= words.minY, "notice \(notice) description \(words)")
        #expect(box.contains(notice), "notice \(notice) box \(box)")
        try await quick.flush(); try await close(store, root: root)
    }
}
