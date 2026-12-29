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
        try await host.waitForTestLayout()
        func allViews(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + allViews($0) } }
        #expect(session.messages.contains { materializedRows.contains($0.id) })
        // Materialize the retained history host for this offscreen dependency
        // measurement. This is not an assertion of native tab/AX interaction.
        let browser = try #require(allViews(host).first { $0.accessibilityIdentifier() == "chat-right-conversations" })
        browser.isHidden = false; browser.layoutSubtreeIfNeeded()
        try await browser.waitForTestLayout { browserUpdates > 0 }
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
        try await host.waitForTestLayout { descendants(host).contains { $0 is NSTextView } }
        let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first)
        func reaches(_ editor: NSTextView) -> Bool {
            let area = editor.visibleRect
            let point = editor.convert(CGPoint(x: area.midX, y: area.midY), to: nil)
            guard !area.isEmpty, let hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point) else { return false }
            return hit === editor || hit.isDescendant(of: editor)
        }
        #expect(reaches(editor))
        #expect(window.makeFirstResponder(editor))
        host.rootView = pane(open: true, enabled: false)
        try await host.waitForTestLayout { editor.isHiddenOrHasHiddenAncestor && window.firstResponder !== editor }
        #expect(editor.isHiddenOrHasHiddenAncestor && window.firstResponder !== editor)
        host.rootView = pane(open: false)
        try await host.waitForTestLayout { editor.isHiddenOrHasHiddenAncestor }
        let clock = ContinuousClock()
        func observeNoInput(until deadline: ContinuousClock.Instant, hidden: Bool) async throws {
            repeat {
                host.layoutSubtreeIfNeeded()
                try #require(editor.isHiddenOrHasHiddenAncestor == hidden && !reaches(editor))
                try await clock.sleep(until: min(deadline, clock.now + .milliseconds(10)))
            } while clock.now < deadline
        }
        func beginOpening() async throws {
            let deadline = clock.now + .milliseconds(80)
            host.rootView = pane(open: true)
            try await waitForTestState(.milliseconds(80)) {
                host.layoutSubtreeIfNeeded()
                return !editor.isHiddenOrHasHiddenAncestor
            }
            try await observeNoInput(until: deadline, hidden: false)
        }
        try await beginOpening()
        // Close before the pending reveal completes. Watch for a late receiver
        // throughout the original quiet window, not just at its end.
        host.rootView = pane(open: false)
        try await waitForTestState(.milliseconds(200)) {
            host.layoutSubtreeIfNeeded()
            return editor.isHiddenOrHasHiddenAncestor
        }
        try await observeNoInput(until: clock.now + .milliseconds(800), hidden: true)
        #expect(editor.isHiddenOrHasHiddenAncestor)
        try await beginOpening()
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
        try await withHostedStream(state) { engine, chat, model in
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
            @MainActor func capture(_ name: String) throws {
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
            try await host.waitForTestLayout { rectangles["composer-stop"] != nil }
            let active = try #require(chat.selectedSession?.selectedLeafID)
            var rowUpdates: [UUID: Int] = [:]
            ChatRowUpdateProbe.body = { rowUpdates[$0, default: 0] += 1 }
            defer { ChatRowUpdateProbe.body = nil }
            // Host exists before admission and stays mounted across multiple publications.
            for i in 0..<12 {
                let previous = rowUpdates[active, default: 0]
                await engine.emit("第\(i)段 é 👩🏽‍🎨\n")
                try await waitForTestState(.seconds(2), onTimeout: { Issue.record($0) }) {
                    host.layoutSubtreeIfNeeded()
                    return rowUpdates[active, default: 0] > previous &&
                        chat.selectedSession?.attempts.first?.rawText.contains("第\(i)段") == true
                }
                host.layoutSubtreeIfNeeded()
            }
            #expect(chat.selectedSession?.attempts.first?.rawText.contains("第11段") == true)
            print("R15_STREAM oldRows=\(rowUpdates.filter { oldIDs.contains($0.key) }.values.reduce(0,+)) activeRows=\(rowUpdates.filter { !oldIDs.contains($0.key) }.values.reduce(0,+))")
            #expect(rowUpdates.filter { oldIDs.contains($0.key) }.isEmpty)
            #expect(rowUpdates[active, default: 0] >= 12)
            ChatRowUpdateProbe.body = nil
            let composer = rectangles["composer"]
            let stop = rectangles["composer-stop"]
            #expect(stop != nil, "Stop must be a stable primary action beside the input, not transcript chrome")
            if let stop, let composer { #expect(composer.contains(stop)) }
            let withInspector = try await renderFixture(chat, model: model, width: 1_057, inspector: true)
            let pane = try #require(withInspector["inspector-pane"])
            let visibleStop = try #require(withInspector["composer-stop"])
            #expect(!visibleStop.intersects(pane))
            #expect(horizontallyInside(visibleStop, width: 1_057))
            try capture("a")
            @MainActor func visit(_ id: UUID) async throws {
                try chat.selectSession(id)
                rectangles.removeAll()
                let key = id == session.id ? "composer-stop" : id == closed.id ? "composer-readonly" : "composer-send"
                // A new session can reuse the same send frame as Draft B. In that
                // case check the live composer rather than expect another size change.
                try await host.waitForTestLayout {
                    guard chat.selectedSession?.id == id else { return false }
                    if id == session.id || id == other.id || id == closed.id { return rectangles[key] != nil }
                    let editor = descendants(host).compactMap { $0 as? FileDropTextView }.first
                    return editor?.string == "" && HostingControlClick.control("chat-send", in: host) != nil
                }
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
        }
    }

    @Test func longMarkdownRealViewFixture() async throws {
        let source = "# 长回答\n\n| A | B |\n|---|---|\n" +
            String(repeating: "| 中文段落 | `code` 和 **强调** |\n", count: 80)
        var session = try answeredSession(raw: source, status: .completed)
        session.attempts[0].response = .init(rawText: source, finalText: source, finishReason: .stop)
        var state = ChatState(); state.sessions = [session]; state.selectedSessionID = session.id
        let (chat, model, store, root) = try await fixture(state)
        #expect(chat.selectedPath.count == 2)
        let layout = try await renderFixture(chat, model: model, width: 900)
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
        try await withHostedStream(state) { engine, chat, model in
            var rectangles: [String: CGRect] = [:]
            let host = NSHostingView(rootView: ChatWorkbenchView(chat: chat, model: model,
                onChooseModel: {}, onSavedAsset: { _ in }, onAssetsChanged: {}, initiallyFollowsBottom: !readingHistory)
                .observingLayout { rectangles[$0] = $1 })
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 1080, height: 612),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            try await host.waitForTestLayout { rectangles["transcript"] != nil }
            try await chat.send(sessionID: session.id)
            try await waitForTestState(.milliseconds(1000), poll: .milliseconds(10)) { await engine.submissions != 0 }
            let thought = String(repeating: "先看画面再考虑标题。", count: 600)
            let answer = "First answer line\n" + String(repeating: "A night sky over a reading club.\n", count: 40)
            await engine.think(thought)
            let leaf = try #require(chat.selectedSession?.selectedLeafID)
            let earlier = "message-\(session.messages[0].id.uuidString)"
            try await host.waitForTestLayout {
                chat.thoughtPreview.text == thought && rectangles[readingHistory ? earlier : "original-version-\(leaf.uuidString)"] != nil
            }
            #expect(chat.thoughtPreview.text == thought)
            @MainActor func frame(_ name: String) throws -> CGFloat {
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
        }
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
        let layout = try await renderFixture(chat, model: model, width: 620, scrolledUp: true)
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
        let layout = try await renderFixture(chat, model: model, width: 1_300, inspector: true, preparation: "assets")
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
        let layout = try await renderFixture(chat, model: model, width: 1080) { host in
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
            try await host.waitForTestLayout()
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
}
