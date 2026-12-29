import DTestSupport
import DInference
import Foundation
import Darwin
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

extension ChatTests {
    @Test func comparisonKeepsFrozenInputAndPresetExchangeDoesNotRewriteHistory() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.setSystemPrompt("original rules", sessionID: id)
        try await chat.sendAfterDraft("fixed question", sessionID: id)
        let original = try #require(chat.selectedSession?.attempts.first)
        let unbound = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        let beforeInvalidComparison = chat.state
        await #expect(throws: (any Error).self) {
            try await chat.compare(original.id, configuration: unbound, sessionID: id)
        }
        #expect(chat.state == beforeInvalidComparison && chat.saveIssue == nil)
        try chat.setSystemPrompt("different future rules", sessionID: id)
        try chat.updateDraft("unsubmitted future question", sessionID: id)
        var alternative = try #require(chat.selectedSession?.configuration)
        alternative.parameters["temperature"] = .decimal(0.2)
        alternative.parameters["modelID"] = .text("text:another-fixture")
        try await chat.compare(original.id, configuration: alternative, sessionID: id)
        await chat.waitForCompletion()
        let compared = try #require(chat.selectedSession?.attempts.last)
        #expect(compared.messagesJSON == original.messagesJSON && compared.inputs == original.inputs)
        #expect(compared.systemPrompt == original.systemPrompt && compared.comparisonSourceAttemptID == original.id)
        #expect(compared.node.parameters["modelID"] == alternative.parameters["modelID"])
        #expect(chat.selectedSession?.draft == "unsubmitted future question")
        #expect(chat.selectedSession?.attempts.first == original)
        #expect(await engine.requests.count == 2)
        #expect(ChatRequestInspection(attempt: compared).redactedJSON.contains(original.id.uuidString))

        let offered = try #require(try TextModelProfiles.registeredVLM().first { $0.operationID == alternative.operationID })
        alternative.parameters["modelID"] = .text("text:" + offered.revision)
        let preset = ChatPromptPreset(name: "Translate", prompt: "new system", configuration: alternative,
                                      selectionInstruction: "Explain the quoted selection")
        try chat.setPreset(preset); try chat.applyPreset(preset.id, sessionID: id)
        let applied = try #require(chat.selectedSession)
        let appliedJSON = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(applied)) as? [String: Any])
        #expect(appliedJSON["selectionInstruction"] as? String == preset.selectionInstruction)
        var updated = preset; updated.prompt = "changed preset only"; updated.selectionInstruction = "changed future selection only"
        try chat.setPreset(updated)
        #expect(chat.selectedSession == applied)
        #expect(applied.selectionInstruction == preset.selectionInstruction)
        let quoteSource = try chat.quoteSource(kind: .message, id: original.userMessageID, sessionID: id)
        let quote = try ChatQuoteSelection(source: quoteSource, range: NSRange(location: 0, length: 5))
        try await chat.appendQuote(quote, instruction: applied.selectionInstruction ?? "default", sessionID: id)
        #expect(chat.selectedSession?.draft.contains("Explain the quoted selection") == true)
        #expect(chat.selectedSession?.attempts == applied.attempts)
        #expect(await engine.requests.count == 2)
        let forkID = try chat.forkSession(id, leafID: original.assistantMessageID)
        #expect(chat.state.sessions.first { $0.id == forkID }?.selectionInstruction == preset.selectionInstruction)
        var legacyJSON = appliedJSON; legacyJSON.removeValue(forKey: "selectionInstruction")
        let legacy = try JSONDecoder().decode(ChatSession.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        #expect(legacy.selectionInstruction == nil)
        var invalidState = chat.state; invalidState.sessions[0].selectionInstruction = String(repeating: "x", count: 16_385)
        #expect(throws: (any Error).self) { try invalidState.validate() }
        let copiedID = try chat.copyPreset(preset.id, name: "Copy")
        #expect(copiedID != preset.id)
        let bytes = try ChatPresetFile.encode([preset])
        #expect(try ChatPresetFile.decode(bytes) == [preset])
        try chat.importPresets(bytes)
        #expect(chat.state.presets.count == 3)
        #expect(chat.state.presets.first?.prompt == "changed preset only")
        #expect(chat.state.presets.last?.id != preset.id)
        var object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        object["unexpected"] = true
        #expect(throws: (any Error).self) { try chat.importPresets(JSONSerialization.data(withJSONObject: object)) }
        object.removeValue(forKey: "unexpected"); object["version"] = true
        #expect(throws: (any Error).self) { try ChatPresetFile.decode(JSONSerialization.data(withJSONObject: object)) }
        #expect(chat.state.presets.count == 3)
        try await chat.flush()
        #expect(try await store.chatState() == chat.state)
        try await store.close()
    }

    @Test func contextChoicesExcludeMessagesWithoutDeletingHistoryAndPreserveManualTitle() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.rename(id, title: "手动题目")
        try await chat.sendAfterDraft("question", sessionID: id)
        #expect(chat.selectedSession?.title == "手动题目")
        let before = try #require(chat.selectedSession)
        var choices = before.contextChoices ?? .init()
        choices.excludedMessageIDs = [try #require(before.messages.last?.id)]
        choices.tags = ["资料", "👩🏽‍🎨"]; choices.pinned = true
        try chat.updateContextChoices(choices, sessionID: id)
        try chat.updateDraft("next", sessionID: id)
        let preview = try chat.contextPreview(sessionID: id)
        #expect(!preview.messagesJSON.contains("reply 1"))
        #expect(preview.messagesJSON.contains("question"))
        #expect(chat.selectedSession?.messages == before.messages)
        try chat.setDeleted(true, sessionID: id)
        await #expect(throws: (any Error).self) { try await chat.send(sessionID: id) }
        #expect(await engine.requests.count == 1)
        try chat.setDeleted(false, sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.messagesJSON == preview.messagesJSON)
        try await chat.flush(); try await store.close()
    }

    @Test func summaryReplacesReviewedPrefixAndInvalidatesWhenSourceSelectionChanges() async throws {
        let (store, _, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.updateDraft("Original", sessionID: id); try await chat.send(sessionID: id); await chat.waitForCompletion()
        let original = try #require(chat.selectedSession)
        try chat.writeSummary(text: "Reviewed summary", sessionID: id, enabled: true)
        try chat.updateDraft("Next", sessionID: id)
        let preview = try chat.contextPreview(sessionID: id)
        #expect(preview.messagesJSON.contains("Reviewed summary") && !preview.messagesJSON.contains("Original"))
        #expect(preview.summaryUses.map(\.source.coveredMessageIDs) == [original.messages.map(\.id)])
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        try chat.updateDraft("Third", sessionID: id)
        #expect(try chat.contextPreview(sessionID: id).messagesJSON.contains("Reviewed summary"))
        let answer = try #require(original.messages.last)
        _ = try chat.adoptAnswer(answer.id, text: "Changed source", sessionID: id)
        #expect(throws: (any Error).self) { try chat.contextPreview(sessionID: id) }
        let summary = try #require(chat.selectedSession?.contextSummaries?.first)
        try chat.setSummaryEnabled(summary.id, enabled: false, sessionID: id)
        #expect(try chat.contextPreview(sessionID: id).messagesJSON.contains("Changed source"))
        #expect(chat.selectedSession?.messages.prefix(original.messages.count).elementsEqual(original.messages) == true)
        try await chat.flush(); try await store.close()
    }

    @Test func repeatedSummariesDeduplicateMemoryProvenanceAndRecheckPreparedSources() async throws {
        let (store, _, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let scope = ChatMemoryScope.project(try #require(chat.projectIdentity))
        let memory = try ChatMemoryEntry(text: "term", scope: scope, source: .manual, acceptance: .accepted, enabled: true)
        try await chat.writeMemory(memory); try chat.setMemoryScopes([scope], sessionID: id)
        try chat.updateDraft("Start", sessionID: id); try await chat.send(sessionID: id); await chat.waitForCompletion()
        for n in 0..<11 {
            for summary in Dictionary(grouping: chat.selectedSession!.contextSummaries ?? [], by: \.id).values.compactMap({ $0.max { $0.revision < $1.revision } }) where summary.enabled {
                try chat.setSummaryEnabled(summary.id, enabled: false, sessionID: id)
            }
            try chat.writeSummary(text: "Summary \(n)", sessionID: id, enabled: true)
            try chat.updateDraft("Next \(n)", sessionID: id)
            #expect(try chat.contextPreview(sessionID: id).memoryUses == [ChatMemoryUse(memory)])
            try await chat.send(sessionID: id); await chat.waitForCompletion()
            #expect(chat.selectedSession?.attempts.last?.memoryUses == [ChatMemoryUse(memory)])
        }
        let session = try #require(chat.selectedSession)
        let summary = try #require(session.contextSummaries?.last)
        try ChatController.validatePreparedSummaries([summary], session: session, parentID: session.selectedLeafID)
        let sourceAnswer = try #require(summary.source.coveredMessageIDs.first(where: { id in session.messages.contains { $0.id == id && $0.role == .assistant } }))
        _ = try chat.adoptAnswer(sourceAnswer, text: "edited while awaiting source read", sessionID: id)
        #expect(throws: (any Error).self) {
            try ChatController.validatePreparedSummaries([summary], session: chat.selectedSession!, parentID: session.selectedLeafID)
        }
        #expect(throws: (any Error).self) { try chat.writeSummary(text: "missing", sessionID: id, replacingID: UUID()) }
        try await chat.prepareForTermination(); try await store.close()
    }

    @Test func twoTurnsFreezeHistoryAndBranchWithoutLosingOriginal() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.setSystemPrompt("Local instructions", sessionID: id)
        try chat.updateDraft("first 👩🏽‍🎨 e\u{301}", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let firstAssistant = try #require(chat.selectedSession?.selectedLeafID)
        let firstUser = try #require(chat.selectedPath.first?.id)
        try chat.updateDraft("second", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let sent = await engine.requests
        #expect(sent.count == 2)
        if case .text(let second) = sent[1].input {
            #expect(second.messages?.count == 4)
            #expect(second.messages?.first?.role == .system)
            #expect(second.messages?.last?.role == .user)
        } else { Issue.record("Expected text request") }
        let sibling = try chat.editUserMessage(firstUser, text: "revised", sessionID: id)
        #expect(chat.selectedPath.last?.id == sibling)
        try chat.selectLeaf(firstAssistant, sessionID: id)
        #expect(chat.selectedPath.map(\.id).contains(firstUser))
        let fork = try chat.forkSession(id)
        #expect(chat.selectedSession?.originSessionID == id)
        #expect(chat.selectedSession?.id == fork)
        try await chat.flush()
        #expect((try await store.chatState()).sessions.count == 2)
        try await store.close()
    }

    @Test func attachmentPreparationDoesNotWriteAfterProjectExit() async throws {
        let (store, _, old) = try await fixture()
        let id = try old.newSession(); try await old.flush()
        let reference = try await store.publishWorkflowAsset(data: Data("source".utf8), mediaType: "text/plain",
            name: "source.txt", operationID: "d.asset.import").record.reference
        var accepting = true
        let chat = ChatController(store: store, allowsSubmission: { accepting }) { throw DIssue("No inference") }
        await chat.load()
        let (entered, signal) = AsyncStream<Void>.makeStream(), release = DispatchSemaphore(value: 0)
        let blocker = Task.detached { await store.holdChatReadFixture(entered: signal, release: release) }
        defer { release.signal() }
        for await _ in entered { break }
        var started = false
        let operation = Task { @MainActor in
            started = true
            return try await chat.addAttachment(reference, name: "source.txt", sessionID: id)
        }
        try await waitForTestState(.milliseconds(500), onTimeout: { Issue.record($0) }) { started }
        #expect(started)
        accepting = false // same admission closure as a ProjectSession closing/changing Store
        release.signal(); await blocker.value
        await #expect(throws: (any Error).self) { try await operation.value }
        #expect(chat.selectedSession?.attachments.isEmpty == true)
        #expect(try await store.chatState().sessions.first?.attachments.isEmpty == true)
        try await store.close()
    }

    @Test func missingReferencedKnowledgeNeverReturnsCachedHits() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let source = store.rootURL.deletingLastPathComponent().appendingPathComponent("external.txt")
        try Data("moon source".utf8).write(to: source, options: .withoutOverwriting)
        let reference = try await store.importWorkflowFile(at: source, mode: .reference).record.reference
        try await chat.addKnowledgeDocument(reference, name: "external.txt")
        try chat.setKnowledgeScope([reference.assetID], sessionID: id)
        let first = try await chat.searchKnowledge("moon", sessionID: id)
        #expect(first.excerpts.count == 1)
        try chat.useKnowledgeExcerpts(first.excerpts, sessionID: id)
        try chat.updateDraft("First question", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        try #require(chat.selectedSession?.attempts.first?.status == .completed)
        let history = chat.selectedPath
        try chat.updateDraft("Follow up", sessionID: id)
        let moved = source.deletingLastPathComponent().appendingPathComponent("external-moved.txt")
        try FileManager.default.moveItem(at: source, to: moved)
        let missing = try await chat.searchKnowledge("moon", sessionID: id)
        #expect(missing.excerpts.isEmpty && missing.issues.count == 1)
        #expect(missing.issues.first?.code != nil)
        #expect(try Data(contentsOf: moved) == Data("moon source".utf8))
        #expect(chat.state.knowledgeDocuments?.count == 1)
        await #expect(throws: (any Error).self) { try await chat.send(sessionID: id) }
        #expect(chat.selectedPath == history)
        #expect(chat.selectedSession?.draft == "Follow up")
        #expect(await engine.requests.count == 1)
        var choices = ChatContextChoices(); choices.excludedMessageIDs = history.map(\.id)
        try chat.updateContextChoices(choices, sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        #expect(await engine.requests.count == 2)
        #expect(chat.selectedSession?.attempts.last?.messagesJSON.contains("moon source") == false)
        try await store.close()
    }

    @Test func projectStopSignalsGenerationBeforeWaitingForUncooperativeTool() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("ChatGate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Gate.dproject"), name: "Chat gate")
        let engine = ChatGatedEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        let transport = ChatGatedToolTransport()
        let chat = ChatController(store: store, webClient: ChatWebSearchClient(transport: transport)) {
            WorkflowServices(store: store, session: runtime) { _, identity in
                .init(identity: identity, reference: .init(directory: root, revision: identity),
                      backendID: "fixture.text", operationID: WorkflowModelRoutes.qwen35,
                      textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                            profile: TextExecutionCapability.qwen35VLMProfile))
            }
        }
        await chat.load()
        let first = try chat.newSession(); try configure(chat, session: first)
        try chat.updateDraft("start", sessionID: first)
        try await chat.send(sessionID: first)
        await engine.gate.waitSubmitted()
        await #expect(throws: (any Error).self) { try await chat.prepareForBackup() }
        var options = ChatWebOptions(); options.allowed = true
        try chat.setWebOptions(options, sessionID: first)
        let tool = Task { try await chat.executeTool(.webSearch(query: "slow", language: .en), sessionID: first) }
        await transport.gate.waitSubmitted()
        let cancellation = Task { await chat.cancelAll() }
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(10), onTimeout: { Issue.record($0) }) { await engine.cancellations > 0 }
        #expect(await engine.cancellations > 0)
        #expect(chat.isToolRunning && chat.isRunning)
        await engine.gate.release(); await transport.gate.release()
        await cancellation.value
        await #expect(throws: (any Error).self) { try await tool.value }
        #expect(!chat.isRunning && !chat.isToolRunning)
        try await chat.prepareForBackup()
        try await chat.flush(); try await store.close()
    }

    @Test func historyHasNoLegacySessionAndMessageCutoffs() throws {
        var state = ChatState()
        state.sessions = (0..<513).map { _ in ChatSession() }
        var transcript = ChatSession()
        for i in 0..<10_001 {
            let source = ChatImportedSource(format: ChatInterchange.sourceFormat, version: ChatInterchange.sourceVersion,
                sourceSHA256: String(format: "%064x", i / 1000), sourceIndex: i % 1000)
            let m = ChatMessage(parentID: transcript.selectedLeafID, role: i.isMultiple(of: 2) ? .user : .assistant,
                                text: "x", importedSource: source)
            transcript.messages.append(m)
            transcript.selectedLeafID = m.id
        }
        state.sessions[0] = transcript
        try state.validate()
        let frozen = try ChatLedger.make(state, inline: true)
        let decoded = try ChatLedger.decode(frozen.bytes, in: -1)
        #expect(decoded.state == state)
    }
}
