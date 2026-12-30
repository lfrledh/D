import DTestSupport
import AppKit
import DInference
import Foundation
import DWorkbench
import SwiftUI
import Testing
import XCTest
@testable import UI

extension ChatPresentationTests {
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
            let row = try #require(WorkflowTextSampling.recommended(operationID: config.operationID,
                thinking: WorkflowTextSampling.usesThinking(config.parameters)))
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
        func settle() async throws { try await host.waitForTestLayout() }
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
            try await host.waitForTestLayout { descendants(host).contains { $0 is NSTextView } }
        }
        try await settle()
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first)
        builds = 0; updates = 0
        host.rootView = pane(open: false)
        try await host.waitForTestLayout { editor.isHiddenOrHasHiddenAncestor }
        #expect(editor.isHiddenOrHasHiddenAncestor)
        host.rootView = pane(open: true)
        try await host.waitForTestLayout { !editor.isHiddenOrHasHiddenAncestor && editor.string == "保留输入" }
        #expect(descendants(host).contains { $0 === editor })
        #expect(!editor.isHiddenOrHasHiddenAncestor && editor.string == "保留输入")
        print("SIDEBAR_MORPH builds=\(builds) retainedUpdates=\(updates) transitions=2 visibleFrames=NOT_MEASURED")
        #expect(builds <= 6 && updates <= 6, "Only endpoint/reveal updates may reach the retained foreground")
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
                let layout = WorkbenchShellLayout(viewport: host.frame.size, navigationTop: 0,
                    requested: sidebars.requestedWidths(at: width), leading: sidebars.leading, trailing: right)
                try await host.waitForTestLayout {
                    guard let center = sizes["quick-center"], let input = sizes["quick-input"] else { return false }
                    return abs(center.width - layout.center.width) < 1 && abs(input.width - center.width + 24) < 1
                }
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
            try await host.waitForTestLayout {
                quick.category == category && ["quick-settings-host", "quick-assets-host"].allSatisfy { id in
                    descendants(host).contains { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor }
                }
            }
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
        try await host.waitForTestLayout {
            ["composer-send", "paths", "sessions-pane", "inspector-pane"].allSatisfy { rectangles[$0] != nil }
        }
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
        func awaitHitSuppression(_ pane: NSView, losingFocus: Bool) async throws {
            try await waitForTestState(.milliseconds(80)) {
                host.layoutSubtreeIfNeeded()
                return pane.hitTest(.init(x: pane.bounds.midX, y: pane.bounds.midY)) == nil
                    && (!losingFocus || window.firstResponder !== editor)
            }
        }
        func awaitHidden(_ pane: NSView) async throws {
            try await waitForTestState(.milliseconds(500)) {
                host.layoutSubtreeIfNeeded()
                return pane.isHiddenOrHasHiddenAncestor
            }
        }
        sidebars.trailing = false; try await awaitHitSuppression(right, losingFocus: false)
        #expect(right.hitTest(.init(x: right.bounds.midX, y: right.bounds.midY)) == nil)
        #expect(editor.hasMarkedText() && window.firstResponder === editor)
        try await awaitHidden(right)
        #expect(right.isHiddenOrHasHiddenAncestor && !left.isHiddenOrHasHiddenAncestor)
        sidebars.trailing = true
        try await host.waitForTestLayout { !right.isHiddenOrHasHiddenAncestor && right.alphaValue == 1 }
        #expect(editor.hasMarkedText() && window.firstResponder === editor)
        sidebars.leading = false; try await awaitHitSuppression(left, losingFocus: true)
        #expect(left.hitTest(.init(x: left.bounds.midX, y: left.bounds.midY)) == nil)
        #expect(window.firstResponder !== editor)
        try await awaitHidden(left)
        #expect(left.isHiddenOrHasHiddenAncestor && !right.isHiddenOrHasHiddenAncestor)
        sidebars.leading = true
        try await host.waitForTestLayout { !left.isHiddenOrHasHiddenAncestor && left.alphaValue == 1 }
        #expect(descendants(host).contains { $0 === editor })
        #expect(descendants(host).contains { $0 === composer })
        #expect(!left.isHiddenOrHasHiddenAncestor && !right.isHiddenOrHasHiddenAncestor)
        try await close(store, root: root)
    }

    @Test func completeComposerGrowsFromShortDraftWithoutReplacingInput() async throws {
        let session = ChatSession(title: "Composer size")
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        var rectangles: [String: CGRect] = [:]
        let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model, onChooseModel: {},
            onSavedAsset: { _ in }, onAssetsChanged: {}).observingLayout { rectangles[$0] = $1 })
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for size in [CGSize(width: 1280, height: 820), CGSize(width: 1080, height: 580)] {
            window.setContentSize(size); host.layoutSubtreeIfNeeded()
            try await host.waitForTestLayout {
                guard let frame = rectangles["composer-capsule"] else { return false }
                return host.frame.size == size && abs(frame.height - 48) < 1 && descendants(host).contains { $0 is FileDropTextView }
            }
            let editor = try #require(descendants(host).compactMap { $0 as? FileDropTextView }.first)
            let scroll = try #require(editor.enclosingScrollView)
            #expect(scroll.frame.height >= 25 && scroll.frame.height <= 36)
            #expect(abs(try #require(rectangles["composer-capsule"]).height - 48) < 1)
            window.makeFirstResponder(editor)
            // Synthetic edits have no key event. Own each group instead of
            // closing groups that AppKit has scheduled for the end of an event.
            let undo = try #require(editor.undoManager)
            try #require(undo.groupingLevel == 0)
            let groupsByEvent = undo.groupsByEvent
            undo.groupsByEvent = false
            defer { undo.groupsByEvent = groupsByEvent }
            func replaceDraft(_ text: String) {
                editor.breakUndoCoalescing()
                undo.beginUndoGrouping()
                defer { undo.endUndoGrouping() }
                editor.insertText(text, replacementRange: .init(location: 0, length: editor.string.utf16.count))
            }
            replaceDraft("Short draft")
            try await host.waitForTestLayout { editor.string == "Short draft" && scroll.frame.height <= 36 }
            #expect(scroll.frame.height <= 36)
            let shortPlate = try #require(rectangles["composer-capsule"])
            #expect(ChatComposerShape(multiline: false).path(in: shortPlate) == Capsule().path(in: shortPlate))
            let longDraft = String(repeating: "Long draft line\n", count: 40)
            replaceDraft(longDraft)
            try await host.waitForTestLayout { editor.string == longDraft && scroll.frame.height > 100 }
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
            replaceDraft("")
            try await host.waitForTestLayout { editor.string.isEmpty && scroll.frame.height <= 36 }
            #expect(scroll.frame.height <= 36)
            #expect(editor.frame.height <= scroll.contentView.bounds.height + 1,
                    "A shortened draft must release the old document height and overlay gutter")
            #expect(abs(scroll.contentView.bounds.minY) <= 1)
            let clip = scroll.contentView
            let right = clip.convert(NSPoint(x: clip.bounds.maxX - 2, y: clip.bounds.minY + 12), to: host.superview)
            #expect(host.hitTest(right) === editor, "Right-edge typing must recover after shrinking")
            undo.undo()
            try await host.waitForTestLayout { editor.string == longDraft && editor.frame.height > scroll.contentView.bounds.height + 1 }
            #expect(editor.string == longDraft && editor.frame.height > scroll.contentView.bounds.height + 1)
            undo.redo()
            try await host.waitForTestLayout { editor.string.isEmpty && editor.frame.height <= scroll.contentView.bounds.height + 1 }
            #expect(editor.string.isEmpty && editor.frame.height <= scroll.contentView.bounds.height + 1)
        }
        try await chat.flush(); try await close(store, root: root)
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
            try await host.waitForTestLayout { descendants(host).contains { $0 is FileDropTextView } }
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

    @Test func offscreenNativeWindowResizeFocusControl() async throws {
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
            try await editor.waitForTestLayout { abs(editor.frame.width - width) < 1 }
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
            try await host.waitForTestLayout()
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
            func settle() async throws { try await host.waitForTestLayout() }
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
        } catch { _ = await project.requestClose(); throw error }
        _ = await project.requestClose()
        try FileManager.default.removeItem(at: root)
    }
}
