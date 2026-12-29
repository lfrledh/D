import AppKit
import SwiftUI
import Foundation
import DWorkbench
import SwiftStreamingMarkdown
import Testing
@testable import UI

@Suite("Chat display preferences")
@MainActor struct ChatDisplayPreferencesTests {
    @Test func liveThoughtAppendResetAndResizeMatchFreshLayout() {
        let joined = ChatSelectableText.GrowingLayout()
        let sample = String(repeating: "abc 中文 e\u{301}\n", count: 600)
        for (part, size, width) in [(sample, 14.0, 480.0), (sample + "🛠", 14, 480),
                                    (sample + "🛠️ extended", 14, 322), ("e", 14, 220),
                                    ("e\u{301}", 14, 220), ("é", 17, 220), ("other", 17, 220)] {
            let result = joined.fit(part, pointSize: size, width: width)
            let initial = ChatSelectableText.GrowingLayout()
            #expect(result == initial.fit(part, pointSize: size, width: width))
        }
    }

    @Test func queuedWhitespaceFocusRespectsLatestDisabledState() async throws {
        let editor = NSTextView(), coordinator = NativeTextEditor.Coordinator()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = editor
        defer { window.close() }
        coordinator.update(editor, value: "draft", isEditable: true, onEdit: { _ in })
        let request = UUID()
        coordinator.focus(editor, request: request, enabled: true)
        coordinator.focus(editor, request: request, enabled: false)
        try await Task.sleep(for: .milliseconds(30))
        #expect(window.firstResponder !== editor)
        coordinator.focus(editor, request: UUID(), enabled: true)
        try await editor.waitForTestLayout { window.firstResponder === editor }
        #expect(window.firstResponder === editor)
        #expect(editor.string == "draft")
    }

    @Test func composerMeasuresOnlyActualLines() {
        let font = NSFont.systemFont(ofSize: 14)
        func height(_ text: String) -> CGFloat {
            NativeTextEditor.fittedHeight(text: text, font: font, width: 400, range: 0...180)
        }
        #expect(height("") == height("A short idea"))
        #expect(height("A short idea") < 36)
        #expect(height("A short idea\n") > height("A short idea"))
        #expect(height(String(repeating: "Long line ", count: 80)) == 180)
    }

    @Test func unmarkWithoutSyntheticChangeNotificationKeepsNativeTextOnEcho() {
        let editor = NSTextView(), coordinator = NativeTextEditor.Coordinator()
        editor.delegate = coordinator
        var accepted = "original ", edits: [String] = []
        let publish: (String) -> Void = { accepted = $0; edits.append($0) }
        coordinator.update(editor, value: accepted, isEditable: true, onEdit: publish)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        coordinator.update(editor, value: accepted, isEditable: true, onEdit: publish)
        let composed = editor.string
        editor.unmarkText()
        print("D_IME_UNMARK", "callbacks", edits.count, "marked", editor.hasMarkedText(),
              "nativeCount", editor.string.utf16.count, "acceptedCount", accepted.utf16.count)
        coordinator.update(editor, value: accepted, isEditable: true, onEdit: publish)
        #expect(editor.string == composed)
    }

    @Test func nativeInputReceivesReadableAccessibilityName() throws {
        let editor = NativeTextEditor(value: "original", editEpoch: 0, isEditable: true,
            accessibilityIdentifier: "fixture-chat-draft", accessibilityLabel: "Message draft", onEdit: { _ in })
        let host = NSHostingView(rootView: editor)
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSTextView? {
            if let value = view as? NSTextView { return value }
            return view.subviews.compactMap { find($0) }.first
        }
        let text = try #require(find(host))
        #expect(text.accessibilityLabel() == "Message draft")
        #expect(text.accessibilityIdentifier() == "fixture-chat-draft")
        #expect(text.string == "original")
    }

    @Test func composerMeasuresContentWithinBoundWithoutReplacingNativeInput() throws {
        func make(_ value: String, _ color: NSColor) -> NativeTextEditor {
            NativeTextEditor(value: value, editEpoch: 0, isEditable: true,
                onEdit: { _ in }, pointSize: 15, onFileDrop: { _ in }, contentHeight: 52...180,
                transparentBackground: true, foregroundColor: color, placeholder: "Write a message…")
        }
        func find(_ view: NSView) -> NSTextView? {
            if let value = view as? NSTextView { return value }
            return view.subviews.compactMap { find($0) }.first
        }
        let host = NSHostingView(rootView: make("A short idea", .black))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 500)
        host.layoutSubtreeIfNeeded()
        let native = try #require(find(host))
        #expect(host.fittingSize.height <= 60)
        #expect(!native.drawsBackground && native.enclosingScrollView?.drawsBackground == false)
        let manager = try #require(native.undoManager)
        manager.beginUndoGrouping()
        native.insertText("!", replacementRange: NSRange(location: native.string.utf16.count, length: 0))
        manager.endUndoGrouping()
        #expect(manager.canUndo)
        let committed = native.string
        native.setSelectedRange(NSRange(location: 2, length: 0))
        native.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        let composed = native.string
        let selection = native.selectedRange()
        host.rootView = make(committed, .white)
        host.frame.size.width = 340
        host.layoutSubtreeIfNeeded()
        #expect(find(host) === native)
        #expect(native.string == composed && native.hasMarkedText())
        #expect(native.selectedRange() == selection)
        #expect(native.undoManager === manager && manager.canUndo)
        native.unmarkText()
        manager.undo()
        #expect(native.string != composed)
        let long = String(repeating: "A complete paragraph for a long draft.\n", count: 50)
        host.rootView = make(long, .white)
        host.layoutSubtreeIfNeeded()
        #expect(find(host) === native)
        #expect(native.string == long)
        #expect(host.fittingSize.height == 180)
        #expect(native.enclosingScrollView?.hasVerticalScroller == true)
    }

    @Test func preferencesDuringCompositionApplyAfterConfirmationWithoutReplacingOwnerOrText() {
        let editor = NSTextView(), coordinator = NativeTextEditor.Coordinator()
        editor.delegate = coordinator
        var submitted = 0, wrongOwner = 0, edited = ""
        coordinator.update(editor, value: "original", isEditable: true, onEdit: { edited = $0 },
            pointSize: 14, sendsOnReturn: false, onSubmit: { submitted += 1 })
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        let composed = editor.string
        coordinator.update(editor, value: "stale overwrite", isEditable: true,
            onEdit: { _ in wrongOwner += 1 }, pointSize: 28, sendsOnReturn: true, onSubmit: { wrongOwner += 1 })
        #expect(editor.string == composed && editor.hasMarkedText())
        #expect(editor.font?.pointSize == 14)
        #expect(!coordinator.submitIfAllowed(editor, modifiers: []))
        editor.unmarkText()
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
        #expect(editor.string == composed && edited == composed && editor.font?.pointSize == 28)
        #expect(coordinator.submitIfAllowed(editor, modifiers: []))
        #expect(submitted == 1 && wrongOwner == 0)
    }

    @Test func sendShortcutAlwaysDefersMarkedTextAndModifiedNewlines() {
        typealias C = NativeTextEditor.Coordinator
        #expect(!C.shouldSubmit(markedText: true, sendsOnReturn: true, modifiers: []))
        #expect(!C.shouldSubmit(markedText: true, sendsOnReturn: false, modifiers: .command))
        #expect(C.shouldSubmit(markedText: false, sendsOnReturn: true, modifiers: []))
        #expect(C.shouldSubmit(markedText: false, sendsOnReturn: false, modifiers: .command))
        #expect(!C.shouldSubmit(markedText: false, sendsOnReturn: true, modifiers: .shift))
        #expect(!C.shouldSubmit(markedText: false, sendsOnReturn: false, modifiers: [.command, .shift]))
        #expect(!C.shouldSubmit(markedText: false, sendsOnReturn: true, modifiers: .option))
    }

    @Test func globalAndProjectModelsShareOnePreferenceOwner() throws {
        let suiteName = "chat-display-models-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        let global = WorkbenchModel(sessionFactory: { _ in throw DIssue("No inference") }, settings: settings)
        let project = WorkbenchModel(sessionFactory: { _ in throw DIssue("No inference") },
            settings: settings, displaySettingsOwner: global)
        var choice = global.chatDisplaySettings.preferences; choice.textPointSize = 22
        #expect(global.chatDisplaySettings.update(choice))
        #expect(project.chatDisplaySettings.preferences.textPointSize == 22)
        choice = project.chatDisplaySettings.preferences; choice.theme = .dark
        #expect(project.chatDisplaySettings.update(choice))
        #expect(global.chatDisplaySettings.preferences.theme == .dark)
        #expect(ChatDisplayPreferencesState(settings: settings).preferences.textPointSize == 22)
    }

    @Test func defaultsAndMemoryOnlyState() {
        let state = ChatDisplayPreferencesState()
        #expect(state.preferences == ChatDisplayPreferences())
        #expect(state.preferences.theme == .system)
        #expect(state.preferences.textPointSize == 14)
        #expect(state.preferences.transcriptWidth == 760)
        #expect(!state.preferences.wrapsCode)
        #expect(state.preferences.sendShortcut == .return)
        #expect(state.preferences.preferredColorScheme == nil)

        var choice = state.preferences
        choice.theme = .dark
        choice.sendShortcut = .`return`
        #expect(state.update(choice))
        #expect(state.preferences.preferredColorScheme == .dark)
        #expect(ChatDisplayPreferencesState().preferences == ChatDisplayPreferences())
    }

    @Test func automaticChoiceRequiresOneUsableInstallation() {
        #expect(!FirstModelChoice.canAutoSelect(transfer: true, verifying: false, picker: false, awaitingDismissal: false))
        #expect(!FirstModelChoice.canAutoSelect(transfer: false, verifying: true, picker: false, awaitingDismissal: false))
        #expect(!FirstModelChoice.canAutoSelect(transfer: false, verifying: false, picker: false, awaitingDismissal: true))
        #expect(FirstModelChoice.canAutoSelect(transfer: false, verifying: false, picker: false, awaitingDismissal: false))
        #expect(FirstModelChoice.unique([:]) == nil)
        #expect(FirstModelChoice.unique(["a": 0, "b": 1]) == "b")
        #expect(FirstModelChoice.unique(["a": 1, "b": 1]) == nil)
        #expect(FirstModelChoice.unique(["a": 2]) == nil)
        #expect(FirstModelChoice.unique(["a": 2, "b": 1]) == nil)
    }

    @Test func legacyCommandReturnMigratesOnce() throws {
        let name = UUID().uuidString
        let suite = try #require(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let key = ChatDisplayPreferences.storageKey
        let record = Data(#"{"theme":"dark","textPointSize":15,"transcriptWidth":760,"wrapsCode":true,"sendShortcut":"commandReturn"}"#.utf8)
        suite.set(record, forKey: key)
        let state = ChatDisplayPreferencesState(settings: suite)
        #expect(!state.hasInvalidStoredRecord)
        #expect(state.preferences.theme == .dark)
        #expect(state.preferences.textPointSize == 15)
        #expect(state.preferences.sendShortcut == .return)
        #expect(suite.bool(forKey: key + ".returnMigrated"))
        let saved = try #require(suite.data(forKey: key))
        let raw = try #require(try JSONSerialization.jsonObject(with: saved) as? NSDictionary)
        var expected = try #require(try JSONSerialization.jsonObject(with: record) as? [String: Any])
        expected["sendShortcut"] = "return"
        #expect(raw.isEqual(to: expected))
        var choice = state.preferences
        choice.sendShortcut = .commandReturn
        #expect(state.update(choice))
        #expect(ChatDisplayPreferencesState(settings: suite).preferences.sendShortcut == .commandReturn)
    }

    @Test func legacyShortcutWithUnknownFieldDoesNotMigrateOrOverwriteExtensions() throws {
        let name = UUID().uuidString
        let suite = try #require(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let key = ChatDisplayPreferences.storageKey
        let record = Data(#"{"theme":"dark","textPointSize":15,"transcriptWidth":760,"wrapsCode":true,"sendShortcut":"commandReturn","custom":"kept"}"#.utf8)
        suite.set(record, forKey: key)
        let state = ChatDisplayPreferencesState(settings: suite)
        #expect(state.hasInvalidStoredRecord)
        #expect(!suite.bool(forKey: key + ".returnMigrated"))
        let saved = try #require(suite.data(forKey: key))
        let raw = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(raw["custom"] as? String == "kept")
        #expect(raw["sendShortcut"] as? String == "commandReturn")
        var choice = state.preferences
        choice.sendShortcut = .commandReturn
        #expect(!state.update(choice))
        #expect(ChatDisplayPreferencesState(settings: suite).hasInvalidStoredRecord)
        #expect(!suite.bool(forKey: key + ".returnMigrated"))
        #expect(suite.data(forKey: key) == record)
    }

    @Test func validRecordPersistsOnlyInInjectedSuite() throws {
        let suiteName = "chat-display-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        let state = ChatDisplayPreferencesState(settings: settings)
        var choice = state.preferences
        choice.theme = .light
        choice.textPointSize = 28
        choice.transcriptWidth = 1100
        choice.wrapsCode = true
        choice.sendShortcut = .`return`
        #expect(state.update(choice))
        #expect(ChatDisplayPreferencesState(settings: settings).preferences == choice)
        #expect(ChatDisplayPreferencesState().preferences == ChatDisplayPreferences())
        let otherName = "chat-display-other-\(UUID().uuidString)"
        let otherSettings = try #require(UserDefaults(suiteName: otherName))
        defer { otherSettings.removePersistentDomain(forName: otherName) }
        #expect(ChatDisplayPreferencesState(settings: otherSettings).preferences == ChatDisplayPreferences())

        choice.textPointSize = 29
        #expect(!state.update(choice))
        #expect(ChatDisplayPreferencesState(settings: settings).preferences.textPointSize == 28)
    }

    @Test func invalidRecordIsProtectedUntilExplicitReset() throws {
        let suiteName = "chat-display-invalid-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        let original = Data(#"{"theme":"dark","textPointSize":11,"transcriptWidth":760,"wrapsCode":false,"sendShortcut":"return"}"#.utf8)
        settings.set(original, forKey: ChatDisplayPreferences.storageKey)
        let state = ChatDisplayPreferencesState(settings: settings)
        #expect(state.hasInvalidStoredRecord)
        #expect(state.preferences == ChatDisplayPreferences())
        #expect(!state.update(ChatDisplayPreferences()))
        #expect(settings.data(forKey: ChatDisplayPreferences.storageKey) == original)
        state.reset()
        #expect(!state.hasInvalidStoredRecord)
        #expect(settings.object(forKey: ChatDisplayPreferences.storageKey) == nil)
        #expect(state.update(ChatDisplayPreferences()))
    }

    @Test func externallyDamagedRecordCannotBeOverwritten() throws {
        let suiteName = "chat-display-race-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suiteName))
        defer { settings.removePersistentDomain(forName: suiteName) }
        let state = ChatDisplayPreferencesState(settings: settings)
        settings.set("unknown version", forKey: ChatDisplayPreferences.storageKey)
        var choice = ChatDisplayPreferences()
        choice.theme = .dark
        #expect(!state.update(choice))
        #expect(state.hasInvalidStoredRecord)
        #expect(settings.string(forKey: ChatDisplayPreferences.storageKey) == "unknown version")
    }

    @Test func markdownUsesConfiguredPointSizeAndKeepsImagesDisabled() async {
        var preferences = ChatDisplayPreferences()
        preferences.textPointSize = 22
        preferences.wrapsCode = true
        let config = ChatMarkdownPresentation.config(for: preferences)
        #expect(config.paragraphStyle.textFonts.normal.pointSize == 22)
        // The 12 pt code face scales with the user's 13 pt body reference.
        let expectedCodeSize = CGFloat(22) * 12 / 13
        #expect(config.codeBlockConfig.codeTextFonts.normal.pointSize == expectedCodeSize)
        #expect(config.inlineStyle.codeTextFont.pointSize == expectedCodeSize)
        #expect(!config.imageConfig.enabled)
        #expect(config.codeBlockConfig.wrapsLines)
        // A local theme must win over a contrary system appearance, including
        // code chrome. Syntax highlighting resolves the same scheme in DocumentView.
        for (theme, system, resolved) in [(ChatDisplayPreferences.Theme.light, ColorScheme.dark, ColorScheme.light), (.dark, .light, .dark)] {
            preferences.theme = theme
            let styled = ChatMarkdownPresentation.config(for: preferences, colorScheme: system)
            let palette = preferences.resolvedAppearance.palette(for: resolved)
            #expect(styled.codeBlockConfig.theme == .xcode)
            #expect(styled.codeBlockConfig.foregroundColor == palette.foregroundColor)
            let blockFill = palette.foregroundColor.opacity(0.07)
            #expect(styled.codeBlockConfig.backgroundColor == blockFill)
            #expect(styled.tableStyle.backgroundColor == blockFill)
            #expect(styled.codeBlockConfig.cornerRadius == 10)
            #expect(styled.tableStyle.cornerRadius == 10)
        }
        #expect(!ChatMarkdownPresentation.config.codeBlockConfig.wrapsLines)
        let document = await ChatMarkdownPresentation.parse("**Hello**", pointSize: 22)
        #expect(document != .empty)
        #expect(ChatMarkdownPresentation.literalText(rendered: "**Hello**", raw: "original",
                    streaming: false, showingRaw: true, parsed: "**Hello**", document: document) == "original")
    }
}
