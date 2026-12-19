import AppKit
import DWorkbench
import SwiftUI
import Testing
@testable import UI

@Suite("Message clarity boundaries", .serialized) @MainActor
struct ChatMessageClarityTests {
    @Test func completedAnswerTransferSurvivesMenuOrganization() {
        var calls = 0
        let command = ChatActionMenuItem(id: "transfer-image", title: "Transfer") { calls += 1 }
        let entries = ChatMessageMenuOrganization.organize([command], user: false)
        #expect(entries.map(\.id) == ["transfer-image"])
        entries.first?.action?()
        #expect(calls == 1)
        #expect(ChatMessageMenuOrganization.organize([command], user: true).isEmpty)
        #expect(ChatMessageMenuOrganization.organize([], user: false).isEmpty)
    }

    @Test func fittingMessageToolsExposeOnlyCurrentVariant() async throws {
        let messageID = UUID()
        var shown = Set<String>()
        ChatRowUpdateProbe.messageToolsVariant = { id, variant, visible in
            guard id == messageID else { return }
            if visible { shown.insert(variant) } else { shown.remove(variant) }
        }
        let commands: [ChatActionMenuItem] = [.init(id: "copy", title: "Copy", action: {}),
            .init(id: "edit", title: "Edit", action: {}),
            .init(id: "candidates", title: "Candidates", children: [
                .init(id: "one", title: "One", action: {}), .init(id: "two", title: "Two", action: {})])]
        #expect(ChatMessageMenuOrganization.returnFocusID(user: true, compact: false, commands: commands) == "edit")
        #expect(ChatMessageMenuOrganization.returnFocusID(user: true, compact: true, commands: commands) == "copy")
        #expect(ChatMessageMenuOrganization.returnFocusID(user: true, compact: true, commands: [.init(id: "copy", title: "Copy", enabled: false)]) == nil)
        let tools = ChatMessageTools(commands: commands, menu: [], user: true, contextID: "fitting-fixture",
            identifier: "fixture-tools", candidateIndex: 0, candidateCount: 2,
            focus: .constant(false), menuOpen: .constant(false), moreTitle: "More", copiedTitle: "Copied",
            regenerateHelp: "", readHelp: "", disabledReasons: [:], layoutProbe: nil, messageID: messageID)
        let host = NSHostingView(rootView: tools.frame(maxWidth: .infinity, maxHeight: .infinity))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 300, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close(); ChatRowUpdateProbe.messageToolsVariant = nil }
        for (width, expected) in [(300.0, "candidates"), (100.0, "regular"), (64.0, "compact"), (300.0, "candidates")] {
            window.setContentSize(.init(width: width, height: 100))
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(15)) }
            #expect(shown == [expected], "Only the displayed fitting alternative can own return focus")
        }
    }

    @Test func editingFocusReturnRequiresExactOwnerSessionAndDisplayedPath() throws {
        let owner = NSObject(), otherOwner = NSObject()
        var (session, message, _) = fixture()
        let editID = UUID()
        let original = ChatMessageFocusReturn(owner: ObjectIdentifier(owner), sessionID: session.id,
            editID: editID, messageID: message.id, leafID: session.selectedLeafID)
        #expect(original.matches(owner: ObjectIdentifier(owner), session: session, visible: true))
        #expect(!original.matches(owner: ObjectIdentifier(otherOwner), session: session, visible: true))
        #expect(!original.matches(owner: ObjectIdentifier(owner), session: session, visible: false))
        #expect(!original.matches(owner: ObjectIdentifier(owner), session: ChatSession(), visible: true))
        #expect(!original.matches(owner: ObjectIdentifier(owner), session: nil, visible: true))
        let replacement = ChatMessage(parentID: nil, role: .user, text: "New branch")
        session.messages.append(replacement); session.selectedLeafID = replacement.id
        #expect(!original.matches(owner: ObjectIdentifier(owner), session: session, visible: true))
        var retargeted = original
        retargeted.messageID = replacement.id; retargeted.leafID = replacement.id
        #expect(retargeted.matches(owner: ObjectIdentifier(owner), session: session, visible: true))
        #expect(retargeted.editID == editID && retargeted.token == original.token)
        let repeated = ChatMessageFocusReturn(owner: ObjectIdentifier(owner), sessionID: session.id,
            editID: UUID(), messageID: replacement.id, leafID: replacement.id)
        #expect(repeated.token != original.token)
    }

    @Test func formalLanguageResourcesLoadAndChangeWithoutMissingMessageLabels() throws {
        let store = UILanguageStore(preferredLanguages: ["en"])
        let keys = ["copyMessage", "copyAnswer", "copyCurrent", "copied", "editMessage", "regenerate", "regenerateHelp", "read", "readHelp", "more", "quote", "fork", "generation", "editAnswer", "reproduce", "saveAsset", "artifact", "fields", "raw", "viewRaw", "copyRaw", "details", "detailsTitle", "notSaved", "retrySaveHelp", "preview", "unparsed", "length", "invalidFormat", "notRecorded", "context", "candidates", "sender", "time", "displayedVersion", "edited", "originalVersion", "recordedModel", "model", "modelRevision", "precision", "parameters", "state", "technical", "generating", "stopped", "partial", "failed", "emptyBody", "toolsUnexecuted", "copyCode", "copyTable", "reasonLoading", "reasonSaving", "reasonBusy", "reasonArchived", "reasonModel", "reasonParameters", "reasonNoQuestion", "reasonSpeech"]
        for locale in ["en", "zh-Hans"] {
            try store.select(locale)
            for key in keys {
                let value = store.text("chat.clarity." + key, fallback: "__missing__")
                #expect(!value.isEmpty && value != "__missing__", "Missing loaded message label: \(locale) / \(key)")
            }
            #expect(store.diagnostics.isEmpty)
        }
        try store.select("en")
        #expect(store.text("chat.clarity.copyAnswer", fallback: "missing") == "Copy")
        #expect(store.text("chat.reasoning", fallback: "missing") == "Reasoning")
        #expect(store.text("chat.clarity.retrySaveHelp", fallback: "missing") == "Retry saving without generating again.")
        let english = ChatMarkdownPresentation.config(for: .init(), language: store)
        #expect(english.codeBlockConfig.copyLabel == "Copy Code")
        try store.select("zh-Hans")
        #expect(store.text("chat.clarity.readHelp", fallback: "missing") == "使用系统声音朗读当前显示的回答。")
        #expect(store.text("chat.clarity.retrySaveHelp", fallback: "missing") == "只重试保存，不重新生成。")
        #expect(ChatMarkdownPresentation.config(for: .init(), language: store).codeBlockConfig.copyLabel != english.codeBlockConfig.copyLabel)
    }

    func fixture() -> (ChatSession, ChatMessage, ChatAttempt) {
        var s = ChatSession(title: "Fixture")
        let user = ChatMessage(parentID: nil, role: .user, text: "Question")
        var a = ChatAttempt(sessionID: s.id, userMessageID: user.id, assistantMessageID: UUID(),
            node: .init(operationID: WorkflowModelRoutes.qwen35, title: "Fixture"), messagesJSON: "[]", inputs: [:], systemPrompt: "", status: .completed)
        a.rawText = "<think>private reasoning</think>answer"
        a.response = .init(rawText: a.rawText, reasoningText: "private reasoning", finalText: "answer", finishReason: .stop)
        let m = ChatMessage(id: a.assistantMessageID, parentID: user.id, role: .assistant, text: "", attemptID: a.id)
        s.messages = [user, m]; s.attempts = [a]; s.selectedLeafID = m.id
        return (s, m, a)
    }
    @Test func invisibleThoughtDoesNotProduceARecordedDisclosure() {
        let (_, message, original) = fixture()
        var attempt = original
        let controls = "\n\t \u{0000}\u{001B}\u{200B}\u{2066}"
        attempt.response = .init(rawText: controls, reasoningText: controls, finishReason: .incomplete)
        let content = ChatMessageContent(message: message, attempt: attempt, onPreview: { _ in })
        #expect(content.recordedReasoning == nil)
        #expect(content.attempt?.response?.reasoningText == controls)
    }
    @Test func commandRejectsIdentityChangesButReadsAdvancingStream() {
        var (s, m, a) = fixture()
        let capture = ChatMessageCommandTarget(session: s, message: m, attempt: a)
        #expect(capture.isCurrent(selectedSession: s.id, session: s))
        #expect(!capture.isCurrent(selectedSession: UUID(), session: s))
        s.selectedLeafID = m.parentID
        #expect(!capture.isCurrent(selectedSession: s.id, session: s))
        s.selectedLeafID = m.id
        let revision = ChatTextRevision(messageID: m.id, text: "manual")
        var choices = ChatContextChoices(); choices.revisions = [revision]; choices.adoptedRevisionIDs = [revision.id]; s.contextChoices = choices
        #expect(!capture.isCurrent(selectedSession: s.id, session: s))
        s.contextChoices = nil
        a.status = .running; a.response = nil; a.rawText = "preview"; s.attempts = [a]
        let live = ChatMessageCommandTarget(session: s, message: m, attempt: a)
        #expect(live.isCurrent(selectedSession: s.id, session: s, displayedAttempt: a))
        a.rawText += " next"
        #expect(live.isCurrent(selectedSession: s.id, session: s, displayedAttempt: a))
        #expect(!live.isCurrent(selectedSession: s.id, session: s, displayedAttempt: a, requiresUnchangedValue: true))
    }
    @Test func mainStatusAndSaveFailureRemainIndependent() {
        let (_, _, original) = fixture()
        #expect(ChatMessageNotices.keys(attempt: original, edited: false, pendingSave: false).isEmpty)
        #expect(ChatMessageNotices.keys(attempt: original, edited: false, pendingSave: true) == ["notSaved"])
        var value = original; value.status = .failed; value.response = nil; value.rawText = "partial bytes"
        let keys = ChatMessageNotices.keys(attempt: value, edited: false, pendingSave: true)
        #expect(keys.contains("failed") && keys.contains("unparsed") && keys.contains("notSaved"))
        let edited = ChatMessageNotices.keys(attempt: value, edited: true, revisionOrigin: .edited, pendingSave: false)
        #expect(edited.contains("failed") && edited.contains("edited") && !edited.contains("unparsed"))
        let legacy = ChatMessageNotices.keys(attempt: value, edited: true, pendingSave: false)
        #expect(legacy.contains("versionSelected") && !legacy.contains("edited") && legacy.contains("unparsed"))
        let partial = ChatMessageNotices.keys(attempt: value, edited: true, revisionOrigin: .partialAccepted, pendingSave: false)
        #expect(partial.contains("partialSelected") && partial.contains("failed") && !partial.contains("edited") && partial.contains("unparsed"))
        value.status = .partial; value.response = .init(rawText: "limited", finalText: "limited", finishReason: .length)
        #expect(ChatMessageNotices.keys(attempt: value, edited: false, pendingSave: false).contains("length"))
        value.status = .completed; value.outputFormat = .init(kind: .json)
        #expect(ChatMessageNotices.keys(attempt: value, edited: false, pendingSave: false).contains("invalidFormat"))
    }
    @Test func emptyAnswerNoticeUsesFrozenCauseAndDoesNotRepeatItInTheSummary() {
        let node = WorkflowNode(operationID: WorkflowModelRoutes.qwen35, title: "Fixture",
                                parameters: ["maximumOutputTokens": .integer(512)])
        var attempt = ChatAttempt(sessionID: UUID(), userMessageID: UUID(), assistantMessageID: UUID(),
            node: node, messagesJSON: "[]", inputs: [:], systemPrompt: "", status: .partial)
        attempt.response = .init(rawText: "reasoning", reasoningText: "reasoning", finishReason: .length)
        attempt.languageEnd = .init(.length)
        attempt.issue = "length"
        attempt.issueCode = "partial.length"
        let length = ChatMessageNotices.answerNotice(attempt)
        #expect(length?.emptyAnswer == true)
        #expect(length?.keys.first == "chat.notice.noAnswer")
        let keys = ChatMessageNotices.keys(attempt: attempt, edited: false, pendingSave: true)
        #expect(!keys.contains("emptyBody") && !keys.contains("length") && keys.contains("notSaved"))

        #expect(length?.keys.contains("chat.notice.outputLimitDuringThinking") == true)
        #expect(ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: true) == nil)
        #expect(ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: false) == "length")
        #expect(attempt.issue == "length" && ChatMessageNotices.finishKey(attempt) == "partial.length")

        var independent = attempt
        independent.issueArguments = ["reason": "file unavailable"]
        #expect(ChatMessageNotices.footerIssue(independent, emptyNoticeInBubble: true) == "length")
        independent.issueArguments = nil
        independent.issue = "result could not be saved"
        independent.issueCode = "workflow.failure.resultSaveIncomplete"
        #expect(ChatMessageNotices.footerIssue(independent, emptyNoticeInBubble: true) == independent.issue)
        independent.issueCode = nil
        #expect(ChatMessageNotices.footerIssue(independent, emptyNoticeInBubble: true) == independent.issue)

        attempt.languageEnd = .init(.stopped)
        #expect(ChatMessageNotices.answerNotice(attempt)?.keys == ["partial.stoppedReasoning"])
        attempt.issue = "stopped"
        attempt.issueCode = "partial.stopped"
        #expect(ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: true) == nil)
        attempt.languageEnd = .init(.executionError)
        #expect(ChatMessageNotices.answerNotice(attempt)?.keys == ["partial.interruptedReasoning"])
        attempt.issue = "executionError"
        attempt.issueCode = "partial.interrupted"
        #expect(ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: true) == nil)
        attempt.languageEnd = .init(.executionError, diagnostic: "decoder read failed")
        attempt.issue = "decoder read failed"
        attempt.issueCode = "partial.interrupted"
        #expect(ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: true) == attempt.issue)
        attempt.response = .init(rawText: "", finishReason: .stop)
        attempt.languageEnd = .init(.completed)
        #expect(ChatMessageNotices.answerNotice(attempt)?.keys == ["chat.notice.noAnswer", "chat.notice.noAnswerAfterStop"])

        attempt.response = .init(rawText: "raw", finalText: "", finishReason: .stop,
            effectiveThinkingBudgetTokens: 17, reasoningTokenCount: 17, reasoningEnd: .budget)
        let exhausted = ChatMessageNotices.answerNotice(attempt)
        #expect(exhausted?.keys == ["chat.notice.noAnswer", "chat.notice.noAnswerAfterBudget"] && exhausted?.limit == 17)
        attempt.languageEnd = .init(.length)
        attempt.issue = "length"
        attempt.issueCode = "partial.length"
        #expect(ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: true) == "length")
        attempt.response = .init(rawText: "raw", finalText: "answer", finishReason: .stop,
            effectiveThinkingBudgetTokens: 17, reasoningTokenCount: 17, reasoningEnd: .budget)
        #expect(ChatMessageNotices.answerNotice(attempt)?.keys == ["chat.notice.thinkingBudgetReached"])
        #expect(ChatMessageNotices.footerIssue(attempt, emptyNoticeInBubble: true) == "length")
        attempt.response = nil
        attempt.rawText = "unfinished raw"
        #expect(ChatMessageNotices.answerNotice(attempt) == nil)
    }

    @Test func reasoningAllocationTracksActualFieldsAndKeepsLegacyBudgetAbsent() {
        var node = WorkflowNode(operationID: WorkflowModelRoutes.qwen35, title: "model",
            parameters: ["maximumOutputTokens": .integer(4096), "thinking": .text("model")])
        #expect(QwenBudgetDescription.allocation(node: node, raw: [:]).key == "chat.thinkingBudget.unlimited")
        #expect(node.parameters["thinkingBudgetTokens"] == nil)
        node.parameters["thinkingBudgetTokens"] = .integer(0)
        for (limit, reserve) in [(4096, 1024), (64, 16), (1, 1)] {
            let value = QwenBudgetDescription.allocation(node: node, raw: ["maximumOutputTokens": String(limit)])
            #expect(value.arguments == ["reasoning": String(limit - reserve), "answer": String(reserve)])
        }
        #expect(QwenBudgetDescription.allocation(node: node, raw: ["thinkingBudgetTokens": "4097"]).key == "workflow.issue.thinkingBudgetRange")
        node.parameters["thinking"] = .text("off")
        #expect(QwenBudgetDescription.allocation(node: node, raw: [:]).key == "chat.thinkingBudget.thinkingOff")
    }

    @Test func recommendedSamplingIsOneReversibleChange() throws {
        final class Owner { var values: QwenSamplingEdit.Values = ["topP": .decimal(0.75)] }
        let owner = Owner(), manager = UndoManager()
        manager.groupsByEvent = false
        let previous = owner.values
        let recommended = try #require(WorkflowQwenSampling.recommended(operationID: WorkflowModelRoutes.qwen35, thinking: true))
        #expect(recommended.count == 6)
        manager.beginUndoGrouping()
        QwenSamplingEdit.apply(to: owner, undo: manager, name: "Sampling", before: previous, after: recommended,
            read: { $0.values }, write: { $0.values = $1; return true })
        manager.endUndoGrouping()
        #expect(owner.values == recommended)
        manager.undo()
        #expect(owner.values == previous && !manager.canUndo && manager.canRedo)
        manager.redo()
        #expect(owner.values == recommended)
    }

    @Test func samplingButtonCommitsFieldAndRoutesOneWindowUndo() throws {
        final class Owner { var values: QwenSamplingEdit.Values = [
            "temperature": .decimal(0.31), "topP": .decimal(0.58), "topK": .integer(8),
            "minP": .decimal(0.06), "presencePenalty": .decimal(0.4), "repetitionPenalty": .decimal(1.08)
        ] }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: 320, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: .init(x: 400, y: 40, width: 320, height: 160),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { window.close(); other.close() }

        let host = try #require(window.contentView)
        let input = NSTextField(string: "0.31")
        input.frame = .init(x: 20, y: 100, width: 100, height: 24)
        let button = NSButton(title: "Sampling", target: nil, action: nil)
        button.frame = .init(x: 20, y: 40, width: 150, height: 28)
        host.addSubview(input)
        host.addSubview(button)
        let focus = QwenSamplingFocus()
        focus.registerField(input)
        focus.registerButton(button)
        HostingControlClick.presentKeyWindow(window)
        try #require(window.isKeyWindow)
        try #require(window.makeFirstResponder(input))
        let editor = try #require(input.currentEditor() as? NSTextView)
        try #require(editor.isFieldEditor && window.firstResponder === editor)

        let owner = Owner()
        let before = owner.values
        let row = try #require(WorkflowQwenSampling.recommended(operationID: WorkflowModelRoutes.qwen35, thinking: true))
        try #require(row.count == 6 && row.allSatisfy { before[$0.key] != $0.value })
        let manager = try #require(window.undoManager)
        let otherManager = try #require(other.undoManager)
        try #require(otherManager !== manager)
        let otherHadUndo = otherManager.canUndo
        let applied = focus.perform { actual in
            #expect(actual === manager)
            QwenSamplingEdit.apply(to: owner, undo: actual, name: "Sampling", before: before, after: row,
                read: { $0.values }, write: { $0.values = $1; return true })
        }
        try #require(applied && owner.values == row)
        #expect(window.firstResponder !== editor)
        let undo = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        try #require(NSApp.sendAction(NSSelectorFromString("undo:"), to: nil, from: undo))
        #expect(owner.values == before && otherManager.canUndo == otherHadUndo)
        let redo = NSMenuItem(title: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        try #require(NSApp.sendAction(NSSelectorFromString("redo:"), to: nil, from: redo))
        #expect(owner.values == row)

        try #require(window.makeFirstResponder(input))
        let composing = try #require(input.currentEditor() as? NSTextView)
        composing.setMarkedText("san", selectedRange: .init(location: 3, length: 0), replacementRange: composing.selectedRange())
        try #require(composing.hasMarkedText())
        let marked = composing.markedRange(), selection = composing.selectedRange(), text = composing.string
        var dispatched = false
        #expect(!focus.perform { _ in dispatched = true })
        #expect(!dispatched && window.firstResponder === composing)
        #expect(composing.hasMarkedText() && composing.markedRange() == marked)
        #expect(composing.selectedRange() == selection && composing.string == text)
    }

    @Test func activeStageDoesNotClaimGenerationWhileWaitingForPermission() {
        var (_, _, attempt) = fixture(); attempt.status = .running; attempt.response = nil; attempt.rawText = ""
        for phase in [ChatGenerationPhase.preparing, .awaitingLowMemoryDecision, .lowMemoryExecution, .stopping, .saving] {
            let keys = ChatMessageNotices.keys(attempt: attempt, edited: false, pendingSave: false, activePhase: phase)
            #expect(keys.contains("phase." + phase.rawValue))
            #expect(!keys.contains("generating") && !keys.contains("emptyBody"))
        }
    }

    @Test func detailsPreferPersistedTerminalFactWithoutChangingContent() throws {
        var (_, _, attempt) = fixture()
        attempt.response = nil
        attempt.rawText = "accepted prefix"
        attempt.status = .partial
        attempt.issue = "original diagnostic"
        attempt.languageEnd = .init(.stopped)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(attempt)
        let language = UILanguageStore(preferredLanguages: ["en"])
        #expect(ChatMessageNotices.finishKey(attempt) == "partial.stopped")
        #expect(workflowText(language, ChatMessageNotices.finishKey(attempt)) == "Generation stopped. The generated content is kept.")
        try language.select("zh-Hans")
        #expect(workflowText(language, ChatMessageNotices.finishKey(attempt)) == "已停止生成，已生成的内容保留。")
        #expect(try encoder.encode(attempt) == before)

        attempt.response = .init(rawText: "answer", finalText: "answer", finishReason: .stop)
        for (cause, key) in [(WorkflowLanguageEnd.Cause.inputIntegrity, "partial.integrity"),
                             (.cleanupUnconfirmed, "partial.cleanup"), (.executionError, "partial.interrupted"),
                             (.invalidOutput, "partial.validation"), (.length, "partial.length"), (.unknown, "partial.unknown")] {
            attempt.languageEnd = .init(cause)
            #expect(ChatMessageNotices.finishKey(attempt) == key)
        }
        attempt.languageEnd = .init(.completed)
        #expect(ChatMessageNotices.finishKey(attempt) == "chat.finish.stop")
        attempt.languageEnd = nil
        attempt.response = .init(rawText: "answer", finalText: "answer", finishReason: .length)
        #expect(ChatMessageNotices.finishKey(attempt) == "chat.finish.length")
        attempt.response = .init(rawText: "answer", finalText: "answer", finishReason: .toolCalls)
        #expect(ChatMessageNotices.finishKey(attempt) == "chat.finish.toolCalls")
        attempt.response = nil
        #expect(ChatMessageNotices.finishKey(attempt) == "chat.clarity.notRecorded")
    }

    @Test func capsuleMovesOnlyTheGenericFailureAndKeepsTerminalFacts() {
        var (_, _, attempt) = fixture()
        #expect(ChatMessageNotices.action(nil, hasNotice: true) == .none)
        #expect(ChatMessageNotices.action(attempt, hasNotice: false) == .none)
        attempt.status = .partial
        attempt.languageEnd = .init(.length)
        attempt.issue = "length"
        attempt.issueCode = nil
        #expect(ChatMessageNotices.action(attempt, hasNotice: true) == .failure)
        #expect(ChatMessageNotices.finishKey(attempt) == "partial.length")
        attempt.issueCode = "workflow.stepStatus.failed"
        #expect(ChatMessageNotices.genericFailure(attempt))
        attempt.issueCode = "partial.length"
        #expect(!ChatMessageNotices.genericFailure(attempt))
        #expect(ChatMessageNotices.action(attempt, hasNotice: true) == .details)
        attempt.status = .failed
        attempt.issueCode = "workflow.failure.backendFailed"
        #expect(ChatMessageNotices.action(attempt, hasNotice: true) == .failure)
        #expect(!ChatMessageNotices.genericFailure(attempt))
    }

    @Test func menuKeepsCommandsAndFixedPrimaryOrder() {
        let ids = ["copy", "favorite", "quote", "fork", "context", "edit", "generate", "new-candidate", "compare", "adopt", "adopt-partial", "candidates", "versions", "reproduce", "save", "workflow", "artifact", "fields", "speak", "pause-reading", "stop-reading", "sources", "view-raw", "copy-raw", "details"]
        var executed: [String] = []
        let commands = ids.map { id in ChatActionMenuItem(id: id, title: id) { executed.append(id) } }
        let menu = ChatMessageMenuOrganization.organize(commands, user: false)
        #expect(menu.filter { !$0.isSeparator }.map(\.id) == ["sources", "details", "view-raw", "new-candidate", "reproduce", "adopt-partial", "adopt", "compare", "candidates", "versions", "favorite", "context", "copy", "copy-raw", "quote", "pause-reading", "stop-reading", "fork", "save", "artifact", "fields", "workflow"])
        #expect(menu.filter(\.isSeparator).count == 3)
        #expect(ChatMessageMenuOrganization.organize(commands, user: true).filter { !$0.isSeparator }.map(\.id) == ["details", "generate", "edit", "favorite", "context", "copy", "quote", "fork"])
        let idle = commands.filter { $0.id != "stop-reading" && $0.id != "pause-reading" }
        #expect(ChatMessageMenuOrganization.organize(idle, user: false).contains { $0.id == "speak" })
        #expect(ChatMessageMenuOrganization.primaryIDs(user: true) == ["copy", "edit"])
        #expect(ChatMessageMenuOrganization.primaryIDs(user: false) == ["copy", "new-candidate", "speak"])
        #expect(ChatMessageMenuOrganization.primaryIDs(user: false, compact: true) == ["copy"])
        var valid = false
        let guarded = commands[0].validated { valid }
        guarded.action?(); #expect(executed.isEmpty && !guarded.isCurrent())
        valid = true; guarded.action?(); #expect(executed == ["copy"])
    }
    @Test func answerActionsRejectInspectionBytesButLeaveTranscriptReadable() throws {
        let (session, message, original) = fixture()
        let selected = try #require(session.selectedAnswer(messageID: message.id))
        @MainActor func check(_ attempt: ChatAttempt) {
            #expect(!attempt.permitsAnswerUse)
            #expect(ChatMessageContent.answerText(message: message, attempt: attempt, selectedAnswer: nil).isEmpty)
            #expect(ChatMessageContent.answerText(message: message, attempt: attempt, selectedAnswer: selected).isEmpty)
            let view = ChatMessageContent(message: message, attempt: attempt, onPreview: { _ in })
            #expect(view.primaryText == attempt.answerBody)
            #expect(ChatChannelPresentation(attempt).rawText == original.rawText)
        }
        for cause in [WorkflowLanguageEnd.Cause.inputIntegrity, .cleanupUnconfirmed, .unknown] {
            var value = original
            value.languageEnd = .init(cause)
            check(value)
            value.response = nil
            check(value)
        }
        var value = original
        value.response = .init(rawText: value.rawText, finalText: "prefix", finishReason: .incomplete)
        check(value)
        value.response = .init(rawText: value.rawText, finalText: "prefix", finishReason: .toolCalls)
        check(value)
        value.response = .init(rawText: value.rawText, finalText: "prefix",
                               toolCalls: [.init(id: "call", name: "lookup", arguments: [:])], finishReason: .stop)
        check(value)
        value.response = nil
        value.status = .running
        check(value)
        value.status = .saving
        check(value)
    }

    @Test func answerActionsKeepPermittedPartialAndLegacyText() {
        let (session, message, original) = fixture()
        let user = session.messages[0]
        #expect(ChatMessageContent.answerText(message: user, attempt: nil, selectedAnswer: nil) == user.text)
        #expect(ChatMessageContent.answerText(message: message, attempt: original,
            selectedAnswer: session.selectedAnswer(messageID: message.id)) == "answer")
        var value = original
        value.status = .partial
        value.response = .init(rawText: value.rawText, finalText: "partial", finishReason: .length)
        #expect(ChatMessageContent.answerText(message: message, attempt: value, selectedAnswer: nil) == "partial")
        value.response = nil
        value.rawText = "legacy plain text"
        #expect(ChatMessageContent.answerText(message: message, attempt: value, selectedAnswer: nil) == value.rawText)
    }

    @Test func displayedManualCopyAndOriginalOutputStaySeparate() throws {
        var (s, m, a) = fixture()
        let revision = ChatTextRevision(messageID: m.id, text: "Edited é 👩🏽‍🎨")
        var choices = ChatContextChoices(); choices.revisions = [revision]; choices.adoptedRevisionIDs = [revision.id]; s.contextChoices = choices
        #expect(ChatMessageContent.answerText(message: m, attempt: a, selectedAnswer: s.selectedAnswer(messageID: m.id)) == revision.text)
        #expect(ChatChannelPresentation(a).rawText == a.rawText)
        #expect(s.attempts == [a])
        let view = ChatMessageContent(message: m, attempt: a, selectedAnswer: s.selectedAnswer(messageID: m.id), onPreview: { _ in })
        #expect(view.recordedReasoning == "private reasoning")
    }
    @Test func independentBodyAndToolGeometry() async throws {
        for user in [false, true] {
            var frames: [String: CGRect] = [:]
            func record<V: View>(_ name: String, _ content: V) -> some View {
                content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("clarity-test")) } action: { frames[name] = $0 }
            }
            let root = ChatBubbleLayout(user: user) {
                ChatMessageStack(user: user) {
                    record("bubble", Text("好").padding(.horizontal, 14).padding(.vertical, 12))
                    record("tools", Color.clear.frame(width: user ? 92 : 124, height: 28))
                    record("footer", VStack(spacing: 0) { EmptyView() })
                }
            }.coordinateSpace(name: "clarity-test")
            let host = NSHostingView(rootView: root)
            host.frame = .init(x: 0, y: 0, width: 600, height: 120)
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
            let body = try #require(frames["bubble"]), tools = try #require(frames["tools"])
            #expect(body.width < 80)
            #expect(abs(tools.minY - body.maxY - 6) < 0.5)
            #expect(tools.height == 28 && tools.width == (user ? 92 : 124))
            #expect(abs((user ? body.maxX - tools.maxX : body.minX - tools.minX)) < 0.5)
            #expect((frames["footer"]?.height ?? -1) == 0)
        }
    }
}
