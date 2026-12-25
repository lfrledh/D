import DInference
import Foundation
import Darwin
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

private actor ChatTemplateCapture {
    private(set) var requests: [TextRequest] = []
    private(set) var releases = 0
    func append(_ request: TextRequest) { requests.append(request) }
    func release() { releases += 1 }
}

private actor ChatFixtureEngine: InferenceEngine {
    private(set) var requests: [InferenceRequest] = []
    private var fixedReply: String?
    func setReply(_ value: String) { fixedReply = value }
    private var finishReason: TextFinishReason = .stop
    private var completionGate: ChatOutcomeGate?
    func setCompletionGate(_ gate: ChatOutcomeGate) { completionGate = gate }
    func setFinishReason(_ reason: TextFinishReason) { finishReason = reason }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        requests.append(request)
        let index = requests.count
        let reason = finishReason, gate = completionGate
        await gate?.markSubmitted()
        let final = fixedReply ?? "reply \(index) 👩🏽‍🎨 e\u{301}"
        return .init(id: request.id, events: AsyncThrowingStream { continuation in
            continuation.yield(.textDelta(final)); continuation.finish()
        }, cancel: {}, outcome: {
            await gate?.waitOutcome()
            return .completed(.init(textResponse: .init(rawText: final, finalText: final, finishReason: reason)))
        })
    }
}

private actor ChatOutcomeGate {
    private var submitted = false
    private var open = false
    private var submissionWaiter: CheckedContinuation<Void, Never>?
    private var outcomeWaiters: [CheckedContinuation<Void, Never>] = []
    func markSubmitted() {
        submitted = true; submissionWaiter?.resume(); submissionWaiter = nil
    }
    func waitSubmitted() async {
        if submitted { return }
        await withCheckedContinuation { submissionWaiter = $0 }
    }
    func waitOutcome() async {
        if open { return }
        await withCheckedContinuation { outcomeWaiters.append($0) }
    }
    func release() {
        open = true
        let pending = outcomeWaiters; outcomeWaiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor ChatGatedEngine: InferenceEngine {
    let gate = ChatOutcomeGate()
    private(set) var cancellations = 0
    private(set) var requests: [InferenceRequest] = []
    let delta: String
    init(delta: String = "partial 👩🏽‍🎨 e\u{301}") { self.delta = delta }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        requests.append(request)
        await gate.markSubmitted()
        let delta = self.delta
        return .init(id: request.id, events: AsyncThrowingStream { continuation in
            if !delta.isEmpty { continuation.yield(.textDelta(delta)) }; continuation.finish()
        }, cancel: { await self.recordCancel() }, outcome: {
            await self.gate.waitOutcome(); return .cancelled
        })
    }
    private func recordCancel() { cancellations += 1 }
}

private actor ChatGatedToolTransport: ChatWebTransport {
    let gate = ChatOutcomeGate()
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> ChatWebHTTPResponse {
        await gate.markSubmitted()
        await gate.waitOutcome() // Deliberately uncooperative, as a CPU parse/drain can be.
        try Task.checkCancellation()
        throw ChatWebError.transportFailure
    }
}

// Measure the next publication, including the limit itself and any deduplicated history.
// Use unescaped ASCII so each padding character contributes exactly one byte.
func fillChatStorageForTest(_ state: inout ChatState, after revision: UInt64,
                            paddingSession: Int, leaving freeBytes: Int = 0) throws {
    let limit = 512 * 1024
    state.storageLimitBytes = limit
    try #require(state.sessions[paddingSession].draft.isEmpty)
    let used = try ProjectStore.chatWrite(state, after: revision).byteCount
    let room = limit - used - freeBytes
    try #require((1...1_048_576).contains(room))
    state.sessions[paddingSession].draft = String(repeating: "x", count: room)
    let size = try ProjectStore.chatWrite(state, after: revision).byteCount
    try #require(size == limit - freeBytes)
}

@Suite("Chat sidecar and service", .serialized) @MainActor
struct ChatTests {
    @Test func replayMissingAttemptDoesNotClaimMissingParametersOrSubmit() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.updateDraft("Preserve this draft", sessionID: id)
        let before = chat.state
        await #expect(throws: WorkflowIssue("尝试记录已丢失。", code: "chat.error.missingAttempt")) {
            try await chat.reproduce(UUID(), sessionID: id)
        }
        #expect(chat.state == before)
        #expect(await engine.requests.isEmpty)
        try await store.close()
    }

    @Test(arguments: [Optional<String>.none, "invalid", "-1"])
    func replayMissingOrInvalidSeedKeepsFrozenRecordAndDoesNotUseCurrentSeed(seed: String?) async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try await chat.sendAfterDraft("Original question", sessionID: id)
        let original = try #require(chat.selectedSession?.attempts.first)
        try chat.updateDraft("Keep unsent input", sessionID: id)
        try await chat.flush()
        var state = chat.state, node = original.node
        node.parameters["seed"] = seed.map(WorkflowScalar.text)
        var historical = ChatAttempt(id: original.id, sessionID: id, userMessageID: original.userMessageID,
            assistantMessageID: original.assistantMessageID, node: node, messagesJSON: original.messagesJSON,
            inputs: original.inputs, systemPrompt: original.systemPrompt, createdAt: original.createdAt,
            status: original.status)
        historical.rawText = original.rawText; historical.response = original.response
        historical.output = original.output; historical.languageEnd = original.languageEnd
        state.sessions[0].attempts[0] = historical
        // Invalid seeds are rejected before a record can be persisted. A missing
        // legacy seed is readable, but must not be filled from current settings.
        if seed != nil {
            let before = try await store.chatState()
            // Frozen seed validation supplies both the original diagnostic and its presentation code.
            await #expect(throws: WorkflowIssue("seed 需要完整 UInt64 十进制整数。", code: "workflow.issue.seedUInt64Required")) {
                try await store.saveChatState(state, expectedRevision: state.revision)
            }
            #expect(try await store.chatState() == before)
            #expect(await engine.requests.count == 1)
            try await store.close()
            return
        }
        try await store.saveChatState(state, expectedRevision: state.revision)
        var serviceCalls = 0
        let reader = ChatController(store: store) {
            serviceCalls += 1; throw WorkflowIssue("Unexpected inference service request")
        }
        await reader.load()
        #expect(reader.isLoaded)
        let before = reader.state
        await #expect(throws: WorkflowIssue("旧尝试缺少可重现的冻结参数或种子，不能按当前设置冒充重现。", code: "chat.error.replayMissingParameters")) {
            try await reader.reproduce(original.id, sessionID: id)
        }
        #expect(reader.state == before && reader.selectedSession?.draft == "Keep unsent input")
        #expect(serviceCalls == 0)
        #expect(await engine.requests.count == 1)
        try await store.close()
    }

    @Test func outputFormatIsFrozenForReplayButAutomaticRestoresEmptySystem() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.setSystemPrompt("", sessionID: id)
        try chat.setOutputFormat(.init(kind: .json), sessionID: id)
        try await chat.sendAfterDraft("answer", sessionID: id)
        let original = try #require(chat.selectedSession?.attempts.first)
        #expect(original.outputFormat?.kind == .json && original.messagesJSON.contains("one complete JSON value"))
        #expect(original.outputFormat?.check(original.rawText).status == .invalid)
        let saved = chat.selectedSession?.outputFormat
        #expect(throws: (any Error).self) { try chat.setOutputFormat(.init(kind: .schema), sessionID: id) }
        #expect(chat.selectedSession?.outputFormat == saved)
        try chat.setOutputFormat(.init(), sessionID: id)
        try await chat.reproduce(original.id, sessionID: id); await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.outputFormat == original.outputFormat)
        let requests = await engine.requests
        try #require(requests.count == 2)
        #expect(requests[0].input == requests[1].input)
        try await chat.regenerate(original.userMessageID, sessionID: id); await chat.waitForCompletion()
        let fresh = try #require(chat.selectedSession?.attempts.last)
        #expect(fresh.outputFormat?.kind == .automatic && !fresh.messagesJSON.contains("one complete JSON value"))
        #expect(!fresh.messagesJSON.contains("system"))
        // A fork keeps the chosen branch only, not every candidate in the source session.
        try await chat.compare(original.id, configuration: original.node, sessionID: id); await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.outputFormat == original.outputFormat)
        let fork = try chat.forkSession(id, leafID: original.assistantMessageID)
        #expect(chat.state.sessions.first { $0.id == fork }?.attempts.first?.outputFormat == original.outputFormat)
        try await chat.flush()
        #expect(try await store.chatState().sessions == chat.state.sessions)
        try await store.close()
    }

    @Test func quoteSelectionKeepsOriginDraftAndPersistsExactRangeWithoutSubmitting() async throws {
        let (store, engine, chat) = try await fixture()
        let a = try chat.newSession(); try configure(chat, session: a)
        try await chat.sendAfterDraft("中文👩🏽‍🎨e\u{301}原文", sessionID: a)
        let original = try #require(chat.selectedSession), message = try #require(original.messages.first)
        let source = try chat.quoteSource(kind: .message, id: message.id, sessionID: a)
        let selection = try ChatQuoteSelection(source: source, range: (source.text as NSString).range(of: "👩🏽‍🎨e\u{301}"))
        let b = try chat.newSession(); try chat.updateDraft("Other draft", sessionID: b)
        let assetID = UUID()
        try await chat.appendQuote(selection, instruction: "Explain", sessionID: a, assetID: assetID)
        let updated = try #require(chat.state.sessions.first { $0.id == a })
        #expect(chat.selectedSession?.id == b && chat.selectedSession?.draft == "Other draft")
        #expect(updated.messages == original.messages && updated.attempts == original.attempts)
        #expect(updated.draft.contains(selection.text) && updated.draft.contains("Explain"))
        let attachment = try #require(updated.attachments.last)
        #expect(attachment.sourceOnly == true && attachment.reference.assetID == assetID)
        #expect(try await store.workflowText(attachment.reference) == selection.text)
        #expect(await engine.requests.count == 1)
        let record = try #require(try await store.workflowState().archive?.assets.first { $0.reference == attachment.reference })
        #expect(record.metadata["sourceSHA256"] == source.sha256 && record.metadata["utf16Location"] == String(selection.utf16Location))
        try await chat.prepareForBackup()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("quote.dbackup")
        _ = try await store.createBackup(at: backup)
        let target = store.rootURL.deletingLastPathComponent().appendingPathComponent("quote-restored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: target)
        let restored = try await ProjectStore.open(at: target)
        #expect(try await restored.chatState().sessions == chat.state.sessions)
        #expect(try await restored.workflowText(attachment.reference) == selection.text)
        try await restored.close(); try await store.close()
    }

    @Test func quotePublicationDoesNotAppendAfterProjectExit() async throws {
        let (store, _, old) = try await fixture()
        let id = try old.newSession(); try configure(old, session: id)
        try await old.sendAfterDraft("foo foo", sessionID: id); try await old.flush()
        var accepting = true
        let chat = ChatController(store: store, allowsSubmission: { accepting }) { throw WorkflowIssue("No inference") }
        await chat.load()
        let message = try #require(chat.selectedSession?.messages.first)
        let source = try chat.quoteSource(kind: .message, id: message.id, sessionID: id)
        let quote = try ChatQuoteSelection(source: source, range: NSRange(location: 0, length: 3))
        let before = chat.state
        let (entered, signal) = AsyncStream<Void>.makeStream(), release = DispatchSemaphore(value: 0)
        let blocker = Task.detached { await store.holdChatReadFixture(entered: signal, release: release) }
        defer { release.signal() }
        for await _ in entered { break }
        var started = false
        let operation = Task { @MainActor in
            started = true
            try await chat.appendQuote(quote, instruction: "Explain", sessionID: id)
        }
        for _ in 0..<100 { if started { break }; try await Task.sleep(for: .milliseconds(5)) }
        #expect(started)
        accepting = false
        release.signal(); await blocker.value
        await #expect(throws: (any Error).self) { try await operation.value }
        #expect(chat.state == before)
        #expect(try await store.chatState().sessions == before.sessions)
        try await store.close()
    }

    @Test func reselectedEqualQuoteKeepsItsOwnLocationAndRetryIdentity() async throws {
        let (store, _, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try await chat.sendAfterDraft("foo foo", sessionID: id)
        let message = try #require(chat.selectedSession?.messages.first)
        let source = try chat.quoteSource(kind: .message, id: message.id, sessionID: id)
        let first = try ChatQuoteSelection(source: source, range: NSRange(location: 0, length: 3))
        let second = try ChatQuoteSelection(source: source, range: NSRange(location: 4, length: 3))
        var publication = ChatQuotePublication()
        let firstID = publication.id(for: first)
        _ = try await chat.saveQuote(first, sessionID: id, assetID: firstID)
        #expect(publication.id(for: first) == firstID)
        let secondID = publication.id(for: second)
        #expect(secondID != firstID && publication.id(for: second) == secondID)
        try await chat.appendQuote(second, instruction: "Explain", sessionID: id, assetID: secondID)
        let assets = try await store.workflowState().archive?.assets ?? []
        #expect(assets.first { $0.reference.assetID == firstID }?.metadata["utf16Location"] == "0")
        #expect(assets.first { $0.reference.assetID == secondID }?.metadata["utf16Location"] == "4")
        try await chat.flush(); try await store.close()
    }

    @Test func staleQuotedAnswerRejectsWithoutChangingNewDraft() async throws {
        let (store, _, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try await chat.sendAfterDraft("question", sessionID: id)
        let message = try #require(chat.selectedSession?.messages.last)
        let source = try chat.quoteSource(kind: .message, id: message.id, sessionID: id)
        let quote = try ChatQuoteSelection(source: source, range: NSRange(location: 0, length: 5))
        _ = try chat.adoptAnswer(message.id, text: "new manual version", sessionID: id)
        try chat.updateDraft("Keep new input", sessionID: id)
        let before = chat.state
        await #expect(throws: (any Error).self) { try await chat.appendQuote(quote, instruction: "Explain", sessionID: id) }
        #expect(chat.state == before)
        try await chat.flush(); try await store.close()
    }

    @Test func newCandidateChangesActualSeedButReplayKeepsFrozenRequest() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        var node = try #require(chat.selectedSession?.configuration)
        node.parameters["seed"] = .text("18446744073709551614")
        try chat.updateConfiguration(node, sessionID: id)
        try chat.setSystemPrompt("original system", sessionID: id)
        try chat.updateDraft("fixed question", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let first = try #require(chat.selectedSession?.attempts.first)
        try await chat.regenerate(first.userMessageID, sessionID: id); await chat.waitForCompletion()
        try chat.setSystemPrompt("changed later", sessionID: id)
        node.parameters["temperature"] = .decimal(0.1)
        try chat.updateConfiguration(node, sessionID: id)
        let unfinishedField = id.uuidString + ":temperature"
        chat.parameterText[unfinishedField] = "-"
        chat.invalidParameterFields.insert(unfinishedField)
        await #expect(throws: (any Error).self) {
            try await chat.regenerate(first.userMessageID, sessionID: id)
        }
        try await chat.reproduce(first.id, sessionID: id); await chat.waitForCompletion()
        #expect(chat.parameterText[unfinishedField] == "-")
        #expect(chat.invalidParameterFields.contains(unfinishedField))
        let requests = await engine.requests
        try #require(requests.count == 3)
        if case .text(let original) = requests[0].input, case .text(let newer) = requests[1].input,
           case .text(let replay) = requests[2].input {
            #expect(original.seed == 18_446_744_073_709_551_614)
            #expect(newer.seed != original.seed)
            #expect(replay == original)
        } else { Issue.record("Expected text requests") }
        #expect(chat.selectedSession?.attempts.last?.replayedAttemptID == first.id)
        #expect(chat.selectedSession?.attempts.first == first)
        try await chat.flush()
        let saved = try await store.chatState()
        #expect(saved.sessions.first?.attempts.last?.replayedAttemptID == first.id)
        try await chat.prepareForTermination(); try await store.close()
    }

    @Test func legacyWhitespacePresetRemainsReadableWhileNewWritesRejectIt() async throws {
        let (store, _, chat) = try await fixture()
        var legacy = try await store.chatState()
        legacy.presets = [.init(name: " ", prompt: "old preserved instructions")]
        _ = try await store.saveChatState(legacy, expectedRevision: legacy.revision)
        let reader = ChatController(store: store) { throw WorkflowIssue("No inference in migration test") }
        await reader.load()
        #expect(reader.isLoaded && reader.error == nil)
        _ = try reader.newSession()
        try await reader.flush()
        #expect(try await store.chatState().presets == legacy.presets)
        #expect(throws: (any Error).self) { try reader.setPreset(.init(name: " ", prompt: "new")) }
        #expect(chat.state.presets.isEmpty)
        try await store.close()
    }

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

    @Test func templatePreviewAndSubmissionUseSameUserAndTemplateWithoutInference() async throws {
        let capture = ChatTemplateCapture()
        let (store, engine, chat) = try await fixture(preview: { _, request in
            await capture.append(request)
            return .init(sourceTemplate: "installed", renderedTemplate: "preview", templateTokenIDs: [1, 2], diagnostics: [])
        })
        let id = try chat.newSession(); try configure(chat, session: id)
        var node = try #require(chat.selectedSession?.configuration)
        node.parameters["chatTemplateOverride"] = .text("{{ messages }}")
        node.parameters["seed"] = .text("42")
        try chat.updateConfiguration(node, sessionID: id)
        try chat.updateDraft("问题 👩🏽‍🎨", sessionID: id)
        _ = try await chat.previewTemplate(sessionID: id)
        #expect(await engine.requests.isEmpty)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let request = try #require(await engine.requests.first)
        guard case .text(let text) = request.input else { Issue.record("wrong input"); return }
        #expect(await capture.requests.first == text)
        let user = try #require(chat.selectedSession?.messages.first)
        try chat.selectLeaf(user.id, sessionID: id)
        _ = try await chat.previewTemplate(sessionID: id)
        #expect(await capture.requests.last?.messages == text.messages)
        #expect(await capture.requests.last?.chatTemplateOverride == "{{ messages }}")
        #expect(await engine.requests.count == 1)
        try await chat.flush(); try await store.close()
    }

    @Test func templatePreviewRejectsMismatchedRouteAndReleasesLease() async throws {
        let capture = ChatTemplateCapture()
        let (store, engine, chat) = try await fixture()
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, previewTextTemplate: { _, request in
            await capture.append(request)
            return .init(sourceTemplate: "", renderedTemplate: "", templateTokenIDs: [], diagnostics: [])
        })
        let service = WorkflowServices(store: store, session: runtime) { _, identity in
            .init(identity: identity, reference: .init(directory: store.rootURL), backendID: "fixture",
                  operationID: WorkflowModelRoutes.qwen38, release: { await capture.release() })
        }
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        await #expect(throws: (any Error).self) { _ = try await service.previewLanguageTemplate(node: node, inputs: [:]) }
        #expect(await capture.requests.isEmpty)
        #expect(await capture.releases == 1)
        #expect(await engine.requests.isEmpty)
        try await chat.flush(); try await store.close()
    }

    @Test func presetExportIsSettingsOnlyAndRefusesChangedDestination() async throws {
        let (store, _, chat) = try await fixture()
        let before = await store.snapshot()
        let preset = ChatPromptPreset(name: "中文 👩🏽‍🎨", prompt: "Keep original e\u{301}")
        let parent = store.rootURL.deletingLastPathComponent(), exportID = UUID()
        let receipt = try await store.exportChatPresets([preset], exportID: exportID, directory: parent)
        let file = parent.appendingPathComponent("D-chat-presets-" + exportID.uuidString + ".dexport/presets.json")
        let bytes = try Data(contentsOf: file)
        #expect(try ChatPresetFile.decode(bytes) == [preset])
        try chat.importPresets(bytes)
        #expect(chat.state.presets.first?.id != preset.id)
        #expect(chat.state.presets.first?.prompt == preset.prompt)
        #expect(await store.snapshot() == before)
        #expect(try await store.exportChatPresets([preset], exportID: exportID, directory: parent) == receipt)
        let altered = Data("existing user change".utf8)
        try altered.write(to: file)
        await #expect(throws: (any Error).self) {
            _ = try await store.exportChatPresets([preset], exportID: exportID, directory: parent)
        }
        #expect(try Data(contentsOf: file) == altered)
        try await chat.flush(); try await store.close()
    }

    @Test func selectedAnswerAssetsAndExportsUseAdoptedVersionWithoutReplacingOriginal() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        await engine.setFinishReason(.length)
        try await chat.sendAfterDraft("question", sessionID: id)
        let original = try #require(chat.selectedSession?.attempts.first)
        let text = "Selected manual <answer> 👩🏽‍🎨"
        let revision = try chat.adoptAnswer(original.assistantMessageID, text: text, sessionID: id)
        let asset = try await chat.saveAssistantFinal(original.assistantMessageID, sessionID: id)
        #expect(try await store.workflowText(asset) == text)
        #expect(asset.assetID == revision)
        #expect(try await chat.saveAssistantFinal(original.assistantMessageID, sessionID: id) == asset)
        #expect(try chat.exportSelectedPath(sessionID: id).contains(text))
        #expect(try ChatInterchange.exportHTML(session: #require(chat.selectedSession), leafID: original.assistantMessageID).contains("Selected manual &lt;answer&gt;"))
        let second = try chat.adoptAnswer(original.assistantMessageID, text: "Second version", sessionID: id)
        let asset2 = try await chat.saveAssistantFinal(original.assistantMessageID, sessionID: id)
        #expect(asset2.assetID == second && asset2 != asset)
        #expect(try await store.workflowText(asset) == text)
        #expect(chat.selectedSession?.attempts.first == original)
        try await chat.flush(); try await store.close()
    }

    @Test func partialAnswerAdoptionPreservesOutputAndReopensAsExplicitVersion() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        await engine.setFinishReason(.length)
        try chat.updateDraft("first", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let original = try #require(chat.selectedSession?.attempts.first)
        #expect(original.status == .partial)
        try chat.updateDraft("continue", sessionID: id)
        await #expect(throws: (any Error).self) { try await chat.send(sessionID: id) }
        #expect(await engine.requests.count == 1)
        let revised = "人工采用 👩🏽‍🎨 e\u{301}，保留这个部分继续。"
        let revision = try chat.adoptAnswer(original.assistantMessageID, text: revised, sessionID: id)
        let preview = try chat.contextPreview(sessionID: id)
        #expect(preview.messagesJSON.contains(revised))
        await engine.setFinishReason(.stop)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.first == original)
        #expect(chat.selectedSession?.attempts.last?.messagesJSON == preview.messagesJSON)
        #expect(chat.selectedSession?.contextChoices?.revisions.first?.id == revision)
        try await chat.flush()
        let durable = try await store.chatState()
        #expect(durable.sessions.first?.contextChoices?.adopted[original.assistantMessageID] == revised)
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("adopted.dbackup")
        _ = try await store.createBackup(at: backup)
        let restoredURL = backup.deletingLastPathComponent().appendingPathComponent("AdoptedRestored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: restoredURL)
        let restored = try await ProjectStore.open(at: restoredURL)
        #expect(try await restored.chatState() == durable)
        try await restored.close()
        try await chat.prepareForTermination(); try await store.close()
    }

    @Test func contextPreviewMatchesReplyToEditedUserWithoutExtraDraftOrSeedMutation() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try await chat.sendAfterDraft("question", sessionID: id)
        let original = try #require(chat.selectedSession?.messages.first)
        _ = try chat.editUserMessage(original.id, text: "edited 中文", sessionID: id)
        let stateBefore = chat.state
        let preview = try chat.contextPreview(sessionID: id)
        #expect(chat.state == stateBefore)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.messagesJSON == preview.messagesJSON)
        #expect(await engine.requests.count == 2)
        try await chat.flush(); try await store.close()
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

    @Test func deletionDuringAssetPreparationCannotSubmitOrAddAttempt() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let ref = try await store.publishWorkflowAsset(data: Data("material".utf8), mediaType: "text/plain",
            name: "material.txt", operationID: "d.asset.import").record.reference
        _ = try await chat.addAttachment(ref, name: "material.txt", sessionID: id)
        try chat.updateDraft("request", sessionID: id); try await chat.flush()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let blocker = Task.detached { await store.holdChatReadFixture(entered: signal, release: release) }
        defer { release.signal() }
        for await _ in entered { break }
        var started = false
        let submission = Task { @MainActor in
            started = true
            try await chat.send(sessionID: id)
        }
        for _ in 0..<100 {
            if started { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(started)
        try chat.setDeleted(true, sessionID: id)
        release.signal(); await blocker.value
        await #expect(throws: (any Error).self) { try await submission.value }
        #expect(await engine.requests.isEmpty)
        #expect(chat.selectedSession?.attempts.isEmpty == true)
        try await chat.flush(); try await store.close()
    }

    @Test func newConversationDefaultsUseOnlyInjectedSuiteAndDoNotRewriteExistingSessions() async throws {
        let (store, _, oldChat) = try await fixture()
        let suite = "D.Chat.Defaults." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let chat = ChatController(store: store, settings: settings) { throw WorkflowIssue("No model calls in defaults test") }
        await chat.load()
        let (otherStore, _, _) = try await fixture()
        let other = ChatController(store: otherStore, settings: settings) { throw WorkflowIssue("No model calls in defaults test") }
        await other.load()
        let first = try chat.newSession()
        try chat.setDefaultSystemPrompt("new rules 中文")
        let second = try chat.newSession()
        #expect(chat.state.sessions.first { $0.id == first }?.systemPrompt == "")
        #expect(chat.state.sessions.first { $0.id == second }?.systemPrompt == "new rules 中文")
        _ = try other.newSession()
        #expect(other.selectedSession?.systemPrompt == "new rules 中文")
        try chat.setSystemPrompt("", sessionID: second)
        #expect(chat.selectedSession?.systemPrompt == "")
        #expect(settings.string(forKey: "D.Chat.NewSessionSystemPrompt.v1") == "new rules 中文")
        #expect(oldChat.defaultSystemPrompt == "")
        try chat.setDefaultSystemPrompt("")
        _ = try other.newSession()
        #expect(other.selectedSession?.systemPrompt == "")
        try await other.flush(); try await otherStore.close()
        try await chat.flush(); try await store.close()
    }

    @Test func reviewedSpeechAppendsToEditedDraftAndPersistsSourceWithoutDuplicatingPrompt() async throws {
        let (store, _, original) = try await fixture()
        let id = try original.newSession(); try configure(original, session: id)
        try await original.flush()
        let text = "原声转写 👩🏽‍🎨 e\u{301}"
        let reference = try await store.publishWorkflowAsset(data: Data(text.utf8), mediaType: "text/plain",
            name: "Transcript", operationID: "d.chat.local-transcription").record.reference
        var saved = try await store.chatState()
        saved.sessions[0].pendingSpeechDraft = .init(name: "Transcript", reference: reference, textSnapshot: text, sourceOnly: true)
        _ = try await store.saveChatState(saved, expectedRevision: saved.revision)
        let chat = ChatController(store: store) { throw WorkflowIssue("No inference in this test") }
        await chat.load()
        try chat.updateDraft("手写的新草稿", sessionID: id)
        try chat.adoptSpeechDraft(sessionID: id)
        let session = try #require(chat.selectedSession)
        #expect(session.draft == "手写的新草稿\n" + text)
        #expect(session.pendingSpeechDraft == nil && session.attachments.first?.sourceOnly == true)
        let plan = try ChatContextPlan.build(path: [], attempts: [], prompt: session.draft,
            attachments: session.attachments, system: "")
        #expect(!plan.messagesJSON.contains("Source material"))
        #expect(throws: (any Error).self) { try chat.adoptSpeechDraft(sessionID: id) }
        try await chat.prepareForBackup()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("speech.dbackup")
        _ = try await store.createBackup(at: backup)
        let restoredURL = backup.deletingLastPathComponent().appendingPathComponent("SpeechRestored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: restoredURL)
        let restored = try await ProjectStore.open(at: restoredURL)
        #expect(try await restored.chatState().sessions.first?.attachments == session.attachments)
        #expect(try await restored.workflowData(reference) == Data(text.utf8))
        try await restored.close(); try await store.close()
    }

    @Test func enabledMemoryIsFrozenAndForgetBlocksOldReplayButKeepsHistoryAndBackup() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let projectID = try #require(chat.projectIdentity)
        let entry = try ChatMemoryEntry.manual(text: "Use the term 海风", scope: .project(projectID)).settingEnabled(true)
        // A first persisted value must be revision one; enable is a separate history revision.
        let first = try ChatMemoryEntry(id: entry.id, text: entry.text, scope: entry.scope, source: .manual,
            acceptance: .accepted, enabled: false, createdAt: entry.createdAt)
        try await chat.writeMemory(first); try await chat.writeMemory(entry)
        try chat.setMemoryScopes([.project(projectID)], sessionID: id)
        try chat.updateDraft("Write a sentence", sessionID: id)
        #expect(try chat.contextPreview(sessionID: id).memoryUses == [ChatMemoryUse(entry)])
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let attempt = try #require(chat.selectedSession?.attempts.first)
        #expect(attempt.memoryUses == [ChatMemoryUse(entry)] && attempt.messagesJSON.contains("海风"))
        try await chat.writeMemory(entry.forgotten())
        await #expect(throws: (any Error).self) { try await chat.reproduce(attempt.id, sessionID: id) }
        #expect(await engine.requests.count == 1)
        try chat.updateDraft("Next", sessionID: id)
        #expect(try chat.contextPreview(sessionID: id).memoryUses.isEmpty)
        try await chat.prepareForBackup()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("memory.dbackup")
        _ = try await store.createBackup(at: backup)
        let destination = backup.deletingLastPathComponent().appendingPathComponent("MemoryRestored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination), state = try await restored.chatState()
        #expect(state.sessions.first?.attempts.first == attempt)
        #expect(ChatMemoryEntry.activeProjection(state.memoryEntries ?? [], enabledScopes: [.project(projectID)]).isEmpty)
        try await restored.close(); try await store.close()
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

    @Test func personalMemoryUsesSingleOwnerAcrossProjectsAndForgetRejectsReplay() async throws {
        let (ownerStore, _, owner) = try await fixture(ownsPersonalMemory: true)
        let (aStore, aEngine, a) = try await fixture(personalMemoryProvider: { owner })
        let (bStore, _, b) = try await fixture(personalMemoryProvider: { owner })
        let entry = try ChatMemoryEntry(text: "shared term", scope: .personal, source: .manual, acceptance: .accepted, enabled: true)
        try await a.writeMemory(entry)
        #expect(a.state.memoryEntries == nil && b.state.memoryEntries == nil)
        #expect(owner.state.memoryEntries == [entry])
        let first = try a.newSession(); try configure(a, session: first); try a.setMemoryScopes([.personal], sessionID: first)
        let second = try b.newSession(); try configure(b, session: second); try b.setMemoryScopes([.personal], sessionID: second)
        try a.updateDraft("A", sessionID: first); try b.updateDraft("B", sessionID: second)
        #expect(try b.contextPreview(sessionID: second).messagesJSON.contains("shared term"))
        try await a.send(sessionID: first); await a.waitForCompletion()
        let attempt = try #require(a.selectedSession?.attempts.last)
        try await b.writeMemory(entry.forgotten())
        #expect(try b.contextPreview(sessionID: second).memoryUses.isEmpty)
        await #expect(throws: (any Error).self) { try await a.reproduce(attempt.id, sessionID: first) }
        #expect(await aEngine.requests.count == 1)
        for controller in [a, b, owner] { try await controller.prepareForTermination() }
        for store in [aStore, bStore, ownerStore] { try await store.close() }
    }

    @Test func combinedPersonalAndProjectMemoryBudgetRejectsBeforeHistoryOrDraftMutation() async throws {
        let (ownerStore, _, owner) = try await fixture(ownsPersonalMemory: true, memoryCount: 513)
        let (store, engine, chat) = try await fixture(personalMemoryProvider: { owner }, memoryCount: 512)
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.setMemoryScopes([.personal, .project(try #require(chat.projectIdentity))], sessionID: id)
        try chat.updateDraft("Preserve me", sessionID: id)
        let before = try #require(chat.selectedSession)
        await #expect(throws: (any Error).self) { try await chat.send(sessionID: id) }
        #expect(chat.selectedSession == before && !chat.isRunning)
        #expect(await engine.requests.isEmpty)
        try await chat.prepareForTermination(); try await owner.prepareForTermination()
        try await store.close(); try await ownerStore.close()
    }

    @Test func terminalNoticeIsDurableLengthAwareAndHistoryLoadIsSilent() async throws {
        let (store, engine, chat) = try await fixture()
        var notices: [ChatAttempt] = []; chat.onPersistedTerminal = { notices.append($0) }
        let id = try chat.newSession(); try configure(chat, session: id)
        await engine.setFinishReason(.length)
        try await chat.sendAfterDraft("bounded answer", sessionID: id)
        #expect(notices.count == 1 && notices[0].response?.finishReason == .length)
        #expect(chat.phase.contains("Length limit"))
        #expect(try await store.chatState().sessions.first?.attempts.first == notices.first)
        try await chat.flush(); await chat.retrySave()
        #expect(notices.count == 1)
        let reopened = ChatController(store: store) { throw WorkflowIssue("No new request") }
        reopened.onPersistedTerminal = { notices.append($0) }; await reopened.load()
        #expect(notices.count == 1)
        #expect(try await chat.runFeedback(for: notices[0]).generationTokens == nil)
        #expect(await engine.requests.count == 1)
        try await store.close()
    }

    @Test func pastedPNGUsesRealStoreValidationAndRejectsInvalidWithoutDraftChange() async throws {
        let (store, engine, chat) = try await fixture()
        let sessionID = try chat.newSession()
        try chat.updateDraft("中文👩🏽‍💻 unchanged", sessionID: sessionID)
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR4nGP4/x8AAwAB//wl3FEAAAAASUVORK5CYII=")!
        _ = try await chat.addPastedPNG(png, sessionID: sessionID)
        let attachment = try #require(chat.state.sessions.first?.attachments.first)
        #expect(try await store.workflowData(attachment.reference) == png)
        #expect(attachment.reference.kind == .image)
        await #expect(throws: (any Error).self) { try await chat.addPastedPNG(Data("invalid".utf8), sessionID: sessionID) }
        #expect(chat.state.sessions.first?.draft == "中文👩🏽‍💻 unchanged")
        #expect(chat.state.sessions.first?.attachments.count == 1)
        #expect(await engine.requests.isEmpty)
        try await chat.flush(); try await store.close()
    }

    @Test func droppedGroupPreservesOrderAndNeverAttachesOnlyItsFirstValidMember() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession()
        let a = try await store.publishWorkflowAsset(data: Data("alpha".utf8), mediaType: "text/plain",
            name: "A", operationID: "fixture").record.reference
        let b = try await store.publishWorkflowAsset(data: Data("beta".utf8), mediaType: "text/plain",
            name: "B", operationID: "fixture").record.reference
        let changed = WorkflowAssetReference(projectID: b.projectID, assetID: b.assetID, kind: b.kind, sha256: b.sha256)
        await #expect(throws: (any Error).self) {
            try await chat.addDroppedAttachments([(a, store, "A"), (changed, store, "B")], sessionID: id) { true }
        }
        #expect(chat.selectedSession?.attachments.isEmpty == true)
        await #expect(throws: CancellationError.self) {
            try await chat.addDroppedAttachments([(a, store, "A"), (b, store, "B")], sessionID: id) { false }
        }
        #expect(chat.selectedSession?.attachments.isEmpty == true)
        try await chat.addDroppedAttachments([(a, store, "A"), (b, store, "B")], sessionID: id) {
            chat.state.selectedSessionID == id
        }
        #expect(chat.selectedSession?.attachments.map(\.reference) == [a, b])
        #expect(chat.selectedSession?.attachments.compactMap(\.textSnapshot) == ["alpha", "beta"])
        #expect(await engine.requests.isEmpty)
        try await chat.flush(); try await store.close()
    }

    @Test func explicitSharedAttachmentsCopyOrderAndProtectSourceAndFrozenRequests() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let (source, _, sourceChat) = try await fixture()
        let ref = try await source.publishWorkflowAsset(data: Data("source unchanged".utf8), mediaType: "text/plain", name: "Shared", operationID: "fixture").record.reference
        let original = try await source.workflowData(ref)
        let shared = try await chat.addSharedAttachment(ref, from: source, name: "Shared", sessionID: id)
        let local = try await store.publishWorkflowAsset(data: Data("local".utf8), mediaType: "text/plain", name: "Local", operationID: "fixture").record.reference
        let second = try await chat.addAttachment(local, name: "Local", sessionID: id)
        try chat.moveAttachment(second, by: -1, sessionID: id)
        #expect(chat.selectedSession?.attachments.map(\.id) == [second, shared])
        let snapshot = try #require(chat.selectedSession)
        #expect(snapshot.attachments[1].reference.projectID == (await store.snapshot()).id)
        #expect(try await source.workflowData(ref) == original)
        try chat.updateDraft("Question", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let frozen = try #require(chat.selectedSession?.messages.first { $0.role == .user })
        #expect(frozen.attachments.map(\.id) == [second, shared])
        let requests = await engine.requests
        #expect(requests.count == 1)
        await #expect(throws: (any Error).self) { _ = try await chat.addSharedAttachment(ref, from: source, name: "bad", sessionID: UUID()) }
        #expect(chat.selectedSession?.messages.first { $0.role == .user } == frozen)
        try await chat.prepareForBackup(); try await sourceChat.prepareForBackup()
        try await store.close(); try await source.close()
    }
    private func fixture(ownsPersonalMemory: Bool = false, personalMemoryProvider: @escaping @MainActor () -> ChatController? = { nil }, memoryCount: Int = 0, freeBytes: Int? = nil,
                         publicationCheckpoint: (@Sendable (URL, WorkflowStoreCheckpoint) throws -> Void)? = nil,
                         preview: (@Sendable (ModelReference, TextRequest) async throws -> TextTemplatePreview)? = nil) async throws -> (ProjectStore, ChatFixtureEngine, ChatController) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("Chat-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Conversation.dproject"), name: "Chat CPU")
        if let freeBytes {
            var state = ChatState()
            state.sessions = (0..<17).map { _ in ChatSession(title: "Session") }
            state.selectedSessionID = state.sessions[0].id
            state.sessions[2].draft = "Unrelated saved draft"
            try fillChatStorageForTest(&state, after: 0, paddingSession: 1, leaving: freeBytes)
            try await store.saveChatState(state, expectedRevision: 0)
        }
        if memoryCount > 0 {
            let scope: ChatMemoryScope = ownsPersonalMemory ? .personal : .project(await store.snapshot().id)
            var seeded = ChatState()
            seeded.memoryEntries = try (0..<memoryCount).map { try ChatMemoryEntry(text: "m\($0)", scope: scope, source: .manual, acceptance: .accepted, enabled: true) }
            try await store.saveChatState(seeded, expectedRevision: 0)
        }
        let engine = ChatFixtureEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text", previewTextTemplate: preview)
        let controller = ChatController(store: store, ownsPersonalMemory: ownsPersonalMemory, personalMemoryProvider: personalMemoryProvider) {
            let service = WorkflowServices(store: store, session: runtime) { _, identity in
                .init(identity: identity, reference: .init(directory: root, revision: identity),
                      backendID: "fixture.text", operationID: WorkflowModelRoutes.qwen35,
                      textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                            profile: TextExecutionCapability.qwen35VLMProfile))
            }
            if let publicationCheckpoint {
                let url = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
                service.publicationCheckpoint = { try publicationCheckpoint(url, $0) }
            }
            return service
        }
        await controller.load()
        return (store, engine, controller)
    }
    @Test(arguments: [WorkflowLanguageEnd.Cause.inputIntegrity, .cleanupUnconfirmed])
    func forkPreservesInspectionOnly(_ cause: WorkflowLanguageEnd.Cause) async throws {
        let (store, engine, seed) = try await fixture()
        let sid = try seed.newSession()
        try configure(seed, session: sid)
        try await seed.sendAfterDraft("origin", sessionID: sid)
        try await seed.flush()
        var snapshot = try await store.chatState()
        var source = snapshot.sessions[0].attempts[0]
        source.status = .partial
        source.languageEnd = .init(cause, diagnostic: "kept")
        if source.executionRecords == nil { source.executionRecords = [] }
        snapshot.sessions[0].attempts[0] = source
        try await store.saveChatState(snapshot, expectedRevision: snapshot.revision)
        let chat = ChatController(store: store) { throw WorkflowIssue("unexpected") }
        await chat.load()
        let fork = try chat.forkSession(sid)
        let branch = try #require(chat.selectedSession?.attempts.first)
        #expect(branch.languageEnd == source.languageEnd)
        #expect(branch.executionRecords == source.executionRecords)
        #expect(branch.permitsAnswerUse == false)
        #expect(branch.sessionID == fork && branch.id == source.id)
        try chat.updateDraft("next", sessionID: fork)
        try await chat.flush()
        var old = try await store.chatState()
        let index = try #require(old.sessions.firstIndex { $0.id == fork })
        old.sessions[index].attempts[0].languageEnd = nil
        old.sessions[index].attempts[0].executionRecords = nil
        try await store.saveChatState(old, expectedRevision: old.revision)
        let copy = ChatController(store: store) { throw WorkflowIssue("unexpected") }
        await copy.load()
        #expect(copy.selectedSession?.attempts.first?.executionRecords == source.executionRecords)
        #expect(copy.selectedSession?.attempts.first?.languageEnd == source.languageEnd)
        let restored = try #require(copy.selectedSession)
        let body = try #require(source.response?.finalText)
        #expect(!body.isEmpty && restored.attempts.first?.answerBody == body)
        let exports = try [
            copy.exportSelectedPath(sessionID: fork, markdown: false),
            copy.exportSelectedPath(sessionID: fork),
            ChatInterchange.exportHTML(session: restored, leafID: source.assistantMessageID)
        ]
        for text in exports {
            #expect(text.contains("origin"))
            #expect(!text.contains(body))
        }
        #expect(throws: WorkflowIssue.self) { try copy.quoteSource(kind: .message, id: source.assistantMessageID, sessionID: fork) }
        #expect(throws: WorkflowIssue.self) { try copy.adoptAnswer(source.assistantMessageID, text: "manual", sessionID: fork) }
        #expect(throws: WorkflowIssue.self) { try copy.contextPreview(sessionID: fork) }
        #expect(await engine.requests.count == 1)
        try await store.close()
    }

    private func configure(_ controller: ChatController, session: UUID) throws {
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        node.parameters["maximumPromptTokens"] = .integer(8192)
        // Match the controlled engine used by this fixture, independently of catalog defaults.
        node.parameters["maximumOutputTokens"] = .integer(256)
        try controller.updateConfiguration(node, sessionID: session)
    }
    private func imageData() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(.init(x: 0, y: 0, width: 2, height: 2))
        let image = try #require(context.makeImage()), data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
    @Test func incompleteParametersStayWithControllerAndBlockOnlyTheirOwner() async throws {
        let (store, engine, chat) = try await fixture()
        let a = try chat.newSession(); try configure(chat, session: a)
        try chat.updateDraft("first", sessionID: a)
        try await chat.send(sessionID: a); await chat.waitForCompletion()
        let user = try #require(chat.selectedPath.first)
        let field = a.uuidString + ":temperature"
        chat.parameterText[field] = "-"; chat.invalidParameterFields.insert(field)
        let b = try chat.newSession(); try configure(chat, session: b)
        try chat.updateDraft("independent", sessionID: b)
        try await chat.send(sessionID: b); await chat.waitForCompletion()
        try chat.selectSession(a)
        #expect(chat.parameterText[field] == "-")
        try chat.updateDraft("next", sessionID: a)
        await #expect(throws: (any Error).self) { try await chat.send(sessionID: a) }
        await #expect(throws: (any Error).self) { try await chat.regenerate(user.id, sessionID: a) }
        #expect(await engine.requests.count == 2)
        chat.parameterText[field] = "0.5"; chat.invalidParameterFields.remove(field)
        try await chat.regenerate(user.id, sessionID: a); await chat.waitForCompletion()
        #expect(await engine.requests.count == 3)
        var replacement = try #require(chat.selectedSession?.configuration)
        replacement.parameters["temperature"] = .decimal(0.7)
        chat.parameterText[field] = "0.2"
        let otherField = b.uuidString + ":temperature"
        chat.parameterText[otherField] = "-"; chat.invalidParameterFields.insert(otherField)
        try chat.updateConfiguration(replacement, sessionID: a)
        #expect(chat.parameterText[field] == "0.2")
        try chat.selectModelConfiguration(replacement, sessionID: a)
        #expect(chat.parameterText[field] == nil)
        #expect(chat.selectedSession?.configuration?.parameters["temperature"] == .decimal(0.7))
        #expect(chat.parameterText[otherField] == "-")
        #expect(chat.hasInvalidParameterText(sessionID: b))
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
    @Test func firstEmojiPromptKeepsFullMessageAndPersistsBoundedTitle() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let prompt = String(repeating: "👩🏽‍🎨", count: 40)
        #expect(prompt.utf8.count == 600)
        try chat.updateDraft(prompt, sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        try chat.state.validate()
        try await chat.flush()
        let saved = try await store.chatState()
        let session = try #require(saved.sessions.first(where: { $0.id == id }))
        #expect(session.title == String(repeating: "👩🏽‍🎨", count: 34))
        #expect(session.title.utf8.count == 510)
        #expect(session.messages.first?.text == prompt)
        let frozen = try #require(session.attempts.first?.messagesJSON)
        let messages = try #require(JSONSerialization.jsonObject(with: Data(frozen.utf8)) as? [[String: Any]])
        let parts = try #require(messages.last?["parts"] as? [[String: Any]])
        #expect(parts.last?["text"] as? String == prompt)
        #expect(await engine.requests.count == 1)
        #expect(chat.saveIssue == nil)
        try await store.close()
    }
    @Test func forkOfMaximumByteManualTitlePersistsWithoutChangingSource() async throws {
        let (store, _, chat) = try await fixture()
        let source = try chat.newSession()
        let originalTitle = String(repeating: "A", count: 512)
        try chat.rename(source, title: originalTitle)
        let fork = try chat.forkSession(source)
        try chat.state.validate()
        try await chat.flush()
        let saved = try await store.chatState()
        let original = try #require(saved.sessions.first(where: { $0.id == source }))
        let branch = try #require(saved.sessions.first(where: { $0.id == fork }))
        let suffix = " · 分支"
        #expect(original.title == originalTitle)
        #expect(branch.title == String(originalTitle.prefix(512 - suffix.utf8.count)) + suffix)
        #expect(branch.title.utf8.count == 512)
        #expect(branch.originSessionID == source)
        #expect(chat.saveIssue == nil)
        try await store.close()
    }
    @Test(arguments: [false, true]) func interruptedAttemptReopensReadOnlyUntilExplicitAction(_ full: Bool) async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.updateDraft("resume", sessionID: id)
        // Build a real validated initial record without invoking the fake engine.
        let user = ChatMessage(parentID: nil, role: .user, text: "resume")
        let assistant = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        var node = try #require(chat.selectedSession?.configuration)
        node.parameters["messagesJSON"] = .text("[]")
        var attempt = ChatAttempt(id: try #require(assistant.attemptID), sessionID: id, userMessageID: user.id,
                                  assistantMessageID: assistant.id, node: node, messagesJSON: "[]", inputs: [:], systemPrompt: "")
        attempt.rawText = "partial"
        var saved = chat.state
        let i = try #require(saved.sessions.firstIndex(where: { $0.id == id }))
        saved.sessions[i].messages = [user, assistant]; saved.sessions[i].attempts = [attempt]
        saved.sessions[i].selectedLeafID = assistant.id
        let revision = try await store.chatState().revision
        if full {
            saved.sessions[i].draft = ""
            saved.sessions.append(ChatSession(title: "Archive"))
            try fillChatStorageForTest(&saved, after: revision, paddingSession: 1)
        }
        _ = try await store.saveChatState(saved, expectedRevision: revision)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let restored = ChatController(store: reopened) { throw WorkflowIssue("unexpected inference") }
        await restored.load()
        #expect(restored.state.sessions.first?.attempts.first?.status == .interrupted)
        #expect(restored.state.sessions.first?.attempts.first?.rawText == "partial")
        if full {
            try #require(restored.saveIssueCode == "project.failure.chatRecordSizeLimit")
            let url = reopened.rootURL.deletingLastPathComponent().appendingPathComponent("interrupted.dbackup")
            let savedSidecar = reopened.rootURL.appendingPathComponent("quick-chat.json")
            let disk = try Data(contentsOf: savedSidecar)
            let receipt = try await restored.exportSessionPackage(sessionID: id, to: url)
            try await restored.reloadExportedSession(try #require(receipt))
            try await restored.prepareForTermination()
            #expect(restored.selectedSession?.attempts.first?.status == .interrupted)
            #expect(restored.selectedSession?.attempts.first?.rawText == "partial")
            #expect(try Data(contentsOf: savedSidecar) == disk)
        }
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
    }
    @Test func sidecarRejectsUnknownFieldsAndStaleWrites() async throws {
        let (store, _, chat) = try await fixture()
        _ = try chat.newSession(); try await chat.flush()
        let state = try await store.chatState()
        await #expect(throws: (any Error).self) {
            _ = try await store.saveChatState(state, expectedRevision: state.revision - 1)
        }
        let sidecar = store.rootURL.appendingPathComponent("quick-chat.json")
        let original = try Data(contentsOf: sidecar)
        var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["futureField"] = "must survive"
        let unknown = try JSONSerialization.data(withJSONObject: object)
        try unknown.write(to: sidecar)
        let rejected = ChatController(store: store) { throw WorkflowIssue("unexpected inference") }
        await rejected.load()
        #expect(!rejected.isLoaded)
        try chat.rename(try #require(chat.selectedSession?.id), title: "changed locally")
        await #expect(throws: (any Error).self) { try await chat.flush() }
        #expect(try Data(contentsOf: sidecar) == unknown)
        try await store.close()
    }

    @Test func readsAndBackupDoNotRenewStaleChatWriteAuthority() async throws {
        let (store, _, chat) = try await fixture()
        let id = try chat.newSession(); try await chat.flush()
        let sidecar = store.rootURL.appendingPathComponent("quick-chat.json")
        var external = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        var sessions = try #require(external["sessions"] as? [[String: Any]])
        sessions[0]["title"] = "external title B"
        external["sessions"] = sessions
        let bytes = try JSONSerialization.data(withJSONObject: external, options: [.sortedKeys])
        try bytes.write(to: sidecar, options: .atomic)
        #expect((try await store.chatState()).sessions[0].title == "external title B")
        _ = try await store.backupPlan()
        try chat.rename(id, title: "stale controller edit")
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.flush() }
        #expect(try Data(contentsOf: sidecar) == bytes)
        try await store.close()
    }

    @Test func repeatedMediaOccurrencesKeepDistinctOrderedPortItems() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let image = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
                                                         metadata: .init(width: 2, height: 2), name: "repeat.png",
                                                         operationID: "d.asset.import").record.reference
        _ = try await chat.addAttachment(image, name: "repeat.png", sessionID: id)
        _ = try await chat.addAttachment(image, name: "repeat again.png", sessionID: id)
        try chat.updateDraft("first", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let first = try #require(chat.state.sessions.first?.attempts.first)
        if case .list(_, let items)? = first.inputs["images"]?.datum {
            #expect(items.count == 2)
            #expect(Set(items.map(\.id)).count == 2)
            #expect(items.map(\.value.assetReferences) == [[image], [image]])
        } else { Issue.record("Expected first image list") }
        _ = try await chat.addAttachment(image, name: "repeat next turn.png", sessionID: id)
        try chat.updateDraft("second", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let second = try #require(chat.state.sessions.first?.attempts.last)
        if case .list(_, let items)? = second.inputs["images"]?.datum {
            #expect(items.count == 3)
            #expect(Set(items.map(\.id)).count == 3)
            #expect(items.map(\.value.assetReferences) == [[image], [image], [image]])
        } else { Issue.record("Expected second image list") }
        let messages = try #require(JSONSerialization.jsonObject(with: Data(second.messagesJSON.utf8)) as? [[String: Any]])
        let imageIndexes = messages.flatMap { message in
            (message["parts"] as? [[String: Any]] ?? []).compactMap { part -> Int? in
                guard part["type"] as? String == "image" else { return nil }
                return part["index"] as? Int
            }
        }
        #expect(imageIndexes == [0, 1, 2])
        let requests = await engine.requests
        #expect(requests.count == 2)
        if requests.count == 2, case .text(let body) = requests[1].input {
            #expect(body.allImages.count == 3)
            #expect(body.resolvedMessages.count == 3)
        }
        try await chat.flush(); try await store.close()
    }

    @Test func attachmentPreparationDoesNotWriteAfterProjectExit() async throws {
        let (store, _, old) = try await fixture()
        let id = try old.newSession(); try await old.flush()
        let reference = try await store.publishWorkflowAsset(data: Data("source".utf8), mediaType: "text/plain",
            name: "source.txt", operationID: "d.asset.import").record.reference
        var accepting = true
        let chat = ChatController(store: store, allowsSubmission: { accepting }) { throw WorkflowIssue("No inference") }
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
        for _ in 0..<100 { if started { break }; try await Task.sleep(for: .milliseconds(5)) }
        #expect(started)
        accepting = false // same admission closure as a ProjectSession closing/changing Store
        release.signal(); await blocker.value
        await #expect(throws: (any Error).self) { try await operation.value }
        #expect(chat.selectedSession?.attachments.isEmpty == true)
        #expect(try await store.chatState().sessions.first?.attachments.isEmpty == true)
        try await store.close()
    }

    @Test func originalDocumentAndFrozenInterpretationSurviveIndependentRestore() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let original = Data(base64Encoded: "UEsDBBQAAAAIAAAAIVwm9nT53QAAACYBAAARAAAAd29yZC9kb2N1bWVudC54bWyzsa/IzVEoSy0qzszPs1Uy1DNQUkjNS85PycxLt1UKDXHTtVCyt7Mpt0rJTy7NTc0rUQCqzyu2KrdVyigpKbDS1y9OzkjNTSzWyy9IzQPKpeUX5SaWALlF6frl+UUpBUX5yanFxUDjcnP0jQwMzPRzEzPzlKDG5CYTY05uYlF2aYFucn5uQWJJZlJmTmZJJdgsJZDLkvJTKkF0AYgoAhEldjaK0c4ujiGO0Y4KagpOCk92rH02rf3D/IkrP8zv3/uooffD/L4VsbF2NvpgxfpgffpgI/RhBuoj/GwHAFBLAwQUAAAAAAAAAERdrG4SWtwAAADcAAAAEwAAAFtDb250ZW50X1R5cGVzXS54bWw8VHlwZXMgeG1sbnM9Imh0dHA6Ly9zY2hlbWFzLm9wZW54bWxmb3JtYXRzLm9yZy9wYWNrYWdlLzIwMDYvY29udGVudC10eXBlcyI+PE92ZXJyaWRlIFBhcnROYW1lPSIvd29yZC9kb2N1bWVudC54bWwiIENvbnRlbnRUeXBlPSJhcHBsaWNhdGlvbi92bmQub3BlbnhtbGZvcm1hdHMtb2ZmaWNlZG9jdW1lbnQud29yZHByb2Nlc3NpbmdtbC5kb2N1bWVudC5tYWluK3htbCIvPjwvVHlwZXM+UEsDBBQAAAAAAAAARF1hey9D8gAAAPIAAAALAAAAX3JlbHMvLnJlbHM8UmVsYXRpb25zaGlwcyB4bWxucz0iaHR0cDovL3NjaGVtYXMub3BlbnhtbGZvcm1hdHMub3JnL3BhY2thZ2UvMjAwNi9yZWxhdGlvbnNoaXBzIj48UmVsYXRpb25zaGlwIElkPSJySWQxIiBUeXBlPSJodHRwOi8vc2NoZW1hcy5vcGVueG1sZm9ybWF0cy5vcmcvb2ZmaWNlRG9jdW1lbnQvMjAwNi9yZWxhdGlvbnNoaXBzL29mZmljZURvY3VtZW50IiBUYXJnZXQ9IndvcmQvZG9jdW1lbnQueG1sIi8+PC9SZWxhdGlvbnNoaXBzPlBLAQIUAxQAAAAIAAAAIVwm9nT53QAAACYBAAARAAAAAAAAAAAAAACAAQAAAAB3b3JkL2RvY3VtZW50LnhtbFBLAQIUAxQAAAAAAAAARF2sbhJa3AAAANwAAAATAAAAAAAAAAAAAACAAQwBAABbQ29udGVudF9UeXBlc10ueG1sUEsBAhQDFAAAAAAAAABEXWF7L0PyAAAA8gAAAAsAAAAAAAAAAAAAAIABGQIAAF9yZWxzLy5yZWxzUEsFBgAAAAADAAMAuQAAADQDAAAAAA==")!
        let external = store.rootURL.deletingLastPathComponent().appendingPathComponent("原件 👩🏽‍🎨.docx")
        try original.write(to: external, options: .withoutOverwriting)
        let imported = try await store.importWorkflowFile(at: external).record.reference
        #expect(imported.kind == .document)
        #expect(try Data(contentsOf: external) == original)
        _ = try await chat.addAttachment(imported, name: "原件.docx", sessionID: id)
        let attachment = try #require(chat.selectedSession?.attachments.first)
        #expect(attachment.textSnapshot == "A & B 中文👩🏽‍🎨\n")
        #expect(attachment.documentSnapshot?.sourceSHA256 == imported.sha256)
        #expect(attachment.documentSnapshot?.locations.first?.line == 1)
        #expect(attachment.documentSnapshot?.ocrRequested == false)
        let scannedBytes = DocumentTextExtractorTests().makePDF(pageTexts: [nil])
        let scanned = try await store.publishWorkflowAsset(data: scannedBytes, mediaType: "application/pdf",
            name: "scan.pdf", operationID: "d.asset.import").record.reference
        await #expect(throws: DocumentTextExtractionError.noText(page: 1)) {
            _ = try await chat.addAttachment(scanned, name: "scan.pdf", sessionID: id)
        }
        #expect(chat.selectedSession?.attachments == [attachment])
        #expect(try await store.workflowData(scanned) == scannedBytes)

        let beforeBad = try await store.snapshot()
        let mislabeled = store.rootURL.deletingLastPathComponent().appendingPathComponent("wrong.csv")
        try Data("%PDF-1.4\nASCII PDF bytes".utf8).write(to: mislabeled, options: .withoutOverwriting)
        await #expect(throws: (any Error).self) { _ = try await store.importWorkflowFile(at: mislabeled) }

        await #expect(throws: (any Error).self) {
            _ = try await store.publishWorkflowAsset(data: Data("not a document".utf8),
                mediaType: DocumentTextExtractor.docxMediaType, name: "bad.docx", operationID: "d.asset.import")
        }
        #expect(try await store.snapshot().assets == beforeBad.assets)
        let moved = external.deletingLastPathComponent().appendingPathComponent("原件已移动.docx")
        try FileManager.default.moveItem(at: external, to: moved) // only this test's owned fixture
        try chat.updateDraft("Explain the attached document", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let attempt = try #require(chat.selectedSession?.attempts.first)
        #expect(attempt.messagesJSON.contains("A & B"))
        let requests = await engine.requests
        if case .text(let body) = try #require(requests.first).input {
            #expect(body.allImages.isEmpty)
            #expect(body.resolvedMessages.count == 1)
        } else { Issue.record("Expected document text in a text request") }
        try await chat.flush()
        let before = try await store.chatState()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("document.dbackup")
        _ = try await store.createBackup(at: backup)
        let restoredURL = backup.deletingLastPathComponent().appendingPathComponent("DocumentRestored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: restoredURL)
        let restored = try await ProjectStore.open(at: restoredURL)
        #expect(try await restored.workflowData(imported) == original)
        #expect(try await restored.workflowData(scanned) == scannedBytes)
        let recovered = try #require(try await restored.chatState().sessions.first?.messages.first?.attachments.first)
        let location = try #require(recovered.documentSnapshot?.locations.first)
        let content = try #require(recovered.textSnapshot)
        #expect((content as NSString).substring(with: NSRange(location: location.utf16Offset, length: location.utf16Length)) == "A & B 中文👩🏽‍🎨")

        #expect(try await restored.chatState().sessions == before.sessions)
        #expect(try Data(contentsOf: moved) == original)
        try await restored.close(); try await store.close()
    }

    @Test func knowledgeSelectionFreezesExactExcerptsAndSurvivesBackupWithoutIndex() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let bytes = Data("Unselected prefix\nmoon 中文 👩🏽‍🎨 e\u{301} visible source\nother line".utf8)
        let ref = try await store.publishWorkflowAsset(data: bytes, mediaType: "text/plain",
            name: "Knowledge.txt", operationID: "d.asset.import").record.reference
        try await chat.addKnowledgeDocument(ref, name: "Knowledge.txt")
        await #expect(throws: (any Error).self) { _ = try await chat.searchKnowledge("moon", sessionID: id) }
        try chat.setKnowledgeScope([ref.assetID], sessionID: id)
        let found = try await chat.searchKnowledge("moon", sessionID: id)
        #expect(found.issues.isEmpty)
        let hit = try #require(found.excerpts.first)
        #expect(hit.line == 2 && hit.text == "moon 中文 👩🏽‍🎨 e\u{301} visible source")
        #expect((String(decoding: bytes, as: UTF8.self) as NSString)
            .substring(with: NSRange(location: hit.utf16Offset, length: hit.utf16Length)) == hit.text)
        try chat.useKnowledgeExcerpts([hit], sessionID: id)
        let bad = ChatKnowledgeExcerpt(source: ref, name: "Knowledge.txt", text: "forged",
            utf16Offset: hit.utf16Offset, utf16Length: 6, page: nil, line: 2)
        #expect(throws: (any Error).self) { try chat.useKnowledgeExcerpts([bad], sessionID: id) }
        #expect(chat.selectedSession?.knowledgeExcerpts == [hit])
        try chat.updateDraft("Explain this passage", sessionID: id)
        let before = try chat.contextPreview(sessionID: id)
        #expect(before.messagesJSON.contains(hit.text))
        #expect(!before.messagesJSON.contains("Unselected prefix"))
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let attempt = try #require(chat.selectedSession?.attempts.first)
        #expect(attempt.messagesJSON == before.messagesJSON)
        let question = try #require(chat.selectedSession?.messages.first)
        #expect(question.knowledgeExcerpts == [hit])
        #expect(chat.selectedSession?.knowledgeExcerpts == nil)
        _ = try chat.editUserMessage(question.id, text: "Explain again", sessionID: id)
        #expect(chat.selectedPath.last?.knowledgeExcerpts == [hit])
        try await chat.flush()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("knowledge.dbackup")
        _ = try await store.createBackup(at: backup)
        let destination = backup.deletingLastPathComponent().appendingPathComponent("KnowledgeRestored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination)
        #expect(try await restored.chatState().knowledgeDocuments == chat.state.knowledgeDocuments)
        #expect(try await restored.workflowData(ref) == bytes)
        let reopened = ChatController(store: restored) { throw WorkflowIssue("Search must not create inference services") }
        await reopened.load()
        let rebuilt = try await reopened.searchKnowledge("moon", sessionID: id)
        #expect(rebuilt.excerpts.map(\.text) == found.excerpts.map(\.text))
        #expect(rebuilt.excerpts.map(\.utf16Offset) == found.excerpts.map(\.utf16Offset))
        try chat.removeKnowledgeDocument(ref.assetID)
        #expect(chat.selectedSession?.knowledgeScope == [])
        #expect(chat.selectedSession?.messages.first?.knowledgeExcerpts == [hit])
        #expect(try await store.workflowData(ref) == bytes)
        #expect(await engine.requests.count == 1)
        try await restored.close(); try await store.close()
    }

    @Test func knowledgeReadFailureRetainsFileAndSystemReasons() {
        let source = UUID()
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        let direct = ChatKnowledgeSourceIssue(sourceID: source, name: "external.txt", readFailure: missing)
        #expect(direct.code == "files.issue.missing")
        #expect(direct.arguments["domain"] == NSCocoaErrorDomain)
        #expect(direct.arguments["systemCode"] == String(NSFileReadNoSuchFileError))
        #expect(direct.diagnostic == missing.localizedDescription)

        let denied = AssetFileOperationFailure(.authorization, diagnostic: "access denied", cause: missing)
        let wrapped = ChatKnowledgeSourceIssue(sourceID: source, name: "external.txt", readFailure: denied)
        #expect(wrapped.code == "files.issue.authorization")
        #expect(wrapped.arguments == denied.presentationArguments)
        #expect(wrapped.diagnostic == denied.diagnostic)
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

    @Test func frozenTextAndImageAttachmentsSurviveIndependentBackupRestore() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let text = try await store.publishWorkflowAsset(data: Data("source 👩🏽‍🎨 e\u{301}".utf8), mediaType: "text/plain",
                                                        name: "notes.md", operationID: "d.asset.import").record.reference
        let image = try await store.publishWorkflowAsset(data: imageData(), mediaType: "image/png",
                                                         metadata: .init(width: 2, height: 2), name: "reference.png",
                                                         operationID: "d.asset.import").record.reference
        _ = try await chat.addAttachment(text, name: "notes.md", sessionID: id)
        _ = try await chat.addAttachment(image, name: "reference.png", sessionID: id)
        try chat.updateDraft("Describe", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let request = try #require(await engine.requests.first)
        if case .text(let body) = request.input {
            #expect(body.allImages.count == 1)
            #expect(body.resolvedMessages.first?.parts.count == 3)
        } else { Issue.record("Expected text request") }
        try await chat.flush()
        // Actual v1 text/image sidecar has no newly optional documentSnapshot field.
        let legacyBytes = try Data(contentsOf: store.rootURL.appendingPathComponent("quick-chat.json"))
        #expect(!String(decoding: legacyBytes, as: UTF8.self).contains("documentSnapshot"))
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("chat.dbackup")
        _ = try await store.createBackup(at: backup)
        try await store.close()
        let restoredURL = backup.deletingLastPathComponent().appendingPathComponent("Restored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: restoredURL)
        let restored = try await ProjectStore.open(at: restoredURL)
        let saved = try await restored.chatState()
        #expect(saved.sessions.first?.messages.first?.attachments.map(\.reference) == [text, image])
        #expect(try await restored.workflowData(text) == Data("source 👩🏽‍🎨 e\u{301}".utf8))
        #expect(try await restored.workflowData(image) == imageData())
        try await restored.close()
    }

    @Test func switchingSessionsDoesNotCancelAndCancellationWaitsForDrain() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("ChatGate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Gate.dproject"), name: "Chat gate")
        let engine = ChatGatedEngine()
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        let chat = ChatController(store: store) {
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
        let second = try chat.newSession()
        #expect(chat.selectedSession?.id == second)
        #expect(chat.activeSessionID == first)
        let cancellation = Task { await chat.cancel() }
        await Task.yield()
        #expect(chat.isRunning)
        await engine.gate.release()
        await cancellation.value
        #expect(!chat.isRunning)
        #expect(chat.selectedSession?.id == second)
        #expect(chat.state.sessions.first?.attempts.first?.rawText == "partial 👩🏽‍🎨 e\u{301}")
        #expect(chat.state.sessions.first?.attempts.first?.status == .partial)
        #expect(await engine.cancellations > 0)
        try await chat.prepareForBackup()
        try await chat.flush(); try await store.close()
    }

    @Test func stopBeforeFirstDeltaCanSendAgainWithoutDeletingCancelledAttempt() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("ChatGate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Gate.dproject"), name: "Chat gate")
        let engine = ChatGatedEngine(delta: "")
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        var firstService: WorkflowServices?
        let chat = ChatController(store: store) {
            let service = WorkflowServices(store: store, session: runtime) { _, identity in
                .init(identity: identity, reference: .init(directory: root, revision: identity),
                      backendID: "fixture.text", operationID: WorkflowModelRoutes.qwen35,
                      textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                            profile: TextExecutionCapability.qwen35VLMProfile))
            }
            if firstService == nil { firstService = service }
            return service
        }
        await chat.load()
        let first = try chat.newSession(); try configure(chat, session: first)
        try chat.updateDraft("start", sessionID: first)
        try await chat.send(sessionID: first)
        await engine.gate.waitSubmitted()
        await #expect(throws: (any Error).self) { try await chat.prepareForBackup() }
        let request = try #require(chat.stopRequestID)
        #expect(request == chat.activeAttemptID)
        #expect(chat.requestStop(for: request))
        #expect(chat.isCancelling && chat.isRunning)
        #expect(!chat.requestStop(for: request))
        let stoppingPhase = chat.displayPhase
        firstService?.progressEvent(.init("phase.running"))
        #expect(chat.displayPhase == stoppingPhase)
        let cancellation = Task { await chat.cancel() }
        for _ in 0..<200 {
            if await engine.cancellations > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.cancellations > 0)
        #expect(chat.isRunning)
        await engine.gate.release()
        await cancellation.value
        #expect(!chat.isRunning && !chat.isCancelling && chat.stopRequestID == nil)
        let original = try #require(chat.selectedSession?.attempts.first)
        #expect(original.rawText.isEmpty && original.response == nil && original.status == .cancelled)
        #expect(await engine.cancellations > 0)
        try chat.updateDraft("next question", sessionID: first)
        let preview = try chat.contextPreview(sessionID: first)
        try await chat.send(sessionID: first)
        #expect(chat.stopRequestID != nil && chat.stopRequestID != request)
        #expect(!chat.requestStop(for: request))
        let nextPhase = chat.displayPhase
        firstService?.progressEvent(.init("phase.cancelling"))
        #expect(!chat.isCancelling && chat.displayPhase == nextPhase)
        await chat.waitForCompletion()
        #expect(await engine.requests.count == 2)
        #expect(chat.selectedSession?.attempts.last?.messagesJSON == preview.messagesJSON)
        #expect(chat.selectedSession?.attempts.first == original)
        #expect(chat.selectedSession?.messages.count == 4)
        try await chat.prepareForBackup()
        try await chat.flush(); try await store.close()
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
        for _ in 0..<200 {
            if await engine.cancellations > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.cancellations > 0)
        #expect(chat.isToolRunning && chat.isRunning)
        await engine.gate.release(); await transport.gate.release()
        await cancellation.value
        await #expect(throws: (any Error).self) { try await tool.value }
        #expect(!chat.isRunning && !chat.isToolRunning)
        try await chat.prepareForBackup()
        try await chat.flush(); try await store.close()
    }

    @Test func failedAssetPublicationRetriesWithoutNewInference() async throws {
        let (store, engine, chat) = try await fixture()
        var notices: [ChatAttempt] = []; chat.onPersistedTerminal = { notices.append($0) }
        let id = try chat.newSession(); try configure(chat, session: id)
        // A real owned directory produces retryable mkdir EACCES. A regular file
        // at this path is unsafePath and must remain a terminal protection failure.
        let obstruction = store.rootURL.appendingPathComponent("WorkflowAssets")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: obstruction.path)[.posixPermissions])
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: obstruction.path)
        try chat.updateDraft("save once", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        try #require(chat.pendingSaveAttemptID != nil)
        #expect(notices.isEmpty)
        let savedAttempt = try #require(chat.pendingSaveAttemptID)
        #expect(chat.hasUnsavedResult(savedAttempt))
        #expect(chat.error == WorkflowSaveFailure(reason: ProjectStoreError.io(String(cString: strerror(EACCES))).localizedDescription).localizedDescription)
        await #expect(throws: (any Error).self) { try await chat.prepareForBackup() }
        #expect(await engine.requests.count == 1)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path)
        await chat.retrySave()
        #expect(chat.pendingSaveAttemptID == nil)
        #expect(!chat.hasUnsavedResult(savedAttempt))
        #expect(chat.state.sessions.first?.attempts.first?.status == .completed)
        #expect(await engine.requests.count == 1)
        #expect(notices.count == 1 && notices.first?.status == .completed)
        await chat.retrySave(); try await chat.flush()
        #expect(notices.count == 1)
        try await store.close()
    }

    @Test func publishedAnswerRecordSaveFailureHasExactUnsavedNoticeAndSaveOnlyRecovery() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let gate = ChatOutcomeGate(); await engine.setCompletionGate(gate)
        try chat.updateDraft("record failure fixture", sessionID: id)
        try await chat.send(sessionID: id); await gate.waitSubmitted()
        try await chat.flush()
        let file = store.rootURL.appendingPathComponent("quick-chat.json")
        let before = try Data(contentsOf: file)
        var external = try r51DiskChat(file)
        external.sessions[0].title = "controlled external edit"
        try JSONEncoder().encode(external).write(to: file, options: .atomic)
        await gate.release(); await chat.waitForCompletion()
        let attempt = try #require(chat.selectedSession?.attempts.first)
        #expect(attempt.output != nil && chat.pendingSaveAttemptID == nil && attempt.status == .completed)
        #expect(chat.saveIssue != nil && chat.hasUnsavedResult(attempt.id))
        #expect(!chat.hasUnsavedResult(UUID()))
        #expect(await engine.requests.count == 1)
        // Restore only this test-owned obstruction, never application/user state.
        try before.write(to: file, options: .atomic)
        await chat.retrySave()
        #expect(chat.saveIssue == nil && !chat.hasUnsavedResult(attempt.id))
        #expect(await engine.requests.count == 1)
        #expect(chat.selectedSession?.attempts.first?.rawText == attempt.rawText)
        #expect(chat.selectedSession?.attempts.first?.status == .completed)
        let restored = try await store.chatState()
        #expect(restored.sessions.first?.attempts.first?.rawText == attempt.rawText)
        try await store.close()
    }

    @Test func r51PublishedAnswerCanLeaveSameRevisionExternalChatIntact() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(initialDraft: "Independent recovery")
        try configure(chat, session: id)
        let gate = ChatOutcomeGate()
        await engine.setCompletionGate(gate)
        try await chat.send(sessionID: id)
        await gate.waitSubmitted()
        try await chat.flush()
        let file = store.rootURL.appendingPathComponent("quick-chat.json")
        let manifest = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        var external = try r51DiskChat(file)
        external.sessions[0].title = "Writer two"
        try JSONEncoder().encode(external).write(to: file, options: .atomic)
        await gate.release()
        await chat.waitForCompletion()
        let answer = try #require(chat.selectedSession?.attempts.first)
        let output = try #require(answer.output)
        #expect(answer.status == .completed && chat.pendingSaveAttemptID == nil)
        #expect(chat.saveIssue != nil && chat.hasUnsavedResult(answer.id))
        #expect(external.revision == chat.state.revision)
        let originalManifest = try Data(contentsOf: manifest)
        let root = store.rootURL.deletingLastPathComponent()
        let stale = try await chat.exportSessionPackage(sessionID: id, to: root.appendingPathComponent("first.dbackup"))
        let first = try #require(stale)
        #expect(first.isDetached)
        external.sessions[0].title = "Writer three"
        let latest = try JSONEncoder().encode(external)
        try latest.write(to: file, options: .atomic)
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSession(first) }
        #expect(chat.hasUnsavedResult(answer.id) && chat.hasUnwrittenChanges)
        let saved = root.appendingPathComponent("last.dbackup")
        let ticket = try await chat.exportSessionPackage(sessionID: id, to: saved)
        let receipt = try #require(ticket)
        try await chat.reloadExportedSession(receipt)
        try await chat.prepareForTermination()
        try await store.close(preserveExternalChanges: true)
        #expect(try Data(contentsOf: file) == latest)
        #expect(try Data(contentsOf: manifest) == originalManifest)
        let url = root.appendingPathComponent("independent.dproject")
        _ = try await ProjectStore.restoreBackup(at: saved, to: url)
        let recovered = try await ProjectStore.open(at: url)
        let state = try await recovered.chatState()
        #expect(state.sessions.first?.attempts.first?.rawText == answer.rawText)
        #expect(try await recovered.workflowText(output) == answer.rawText)
        try await recovered.close()
        #expect(await engine.requests.count == 1)
    }

    @Test func terminalRetryConflictRetainsPendingAndProtectsExternalBytes() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        // A real owned directory produces retryable mkdir EACCES. A regular file
        // at this path is unsafePath and must remain a terminal protection failure.
        let obstruction = store.rootURL.appendingPathComponent("WorkflowAssets")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: obstruction.path)[.posixPermissions])
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: obstruction.path)
        try chat.updateDraft("retain preview", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        try #require(chat.pendingSaveAttemptID != nil)
        #expect(chat.error == WorkflowSaveFailure(reason: ProjectStoreError.io(String(cString: strerror(EACCES))).localizedDescription).localizedDescription)
        let preview = try #require(chat.state.sessions.first?.attempts.first?.rawText)
        #expect(!preview.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path)
        let manifest = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let originalManifest = try Data(contentsOf: manifest)
        var object = try #require(JSONSerialization.jsonObject(with: originalManifest) as? [String: Any])
        object["name"] = "external project edit"
        let externalBytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try externalBytes.write(to: manifest, options: .atomic)
        await chat.retrySave()
        #expect(chat.pendingSaveAttemptID != nil)
        #expect(chat.hasUnsavedResult(try #require(chat.state.sessions.first?.attempts.first?.id)))
        #expect(chat.saveIssue != nil)
        #expect(chat.state.sessions.first?.attempts.first?.status == .partial)
        #expect(chat.state.sessions.first?.attempts.first?.rawText == preview)
        #expect(chat.error?.contains(ProjectStoreError.externalModification.localizedDescription) == true)
        await chat.retrySave()
        #expect(chat.error?.contains(ProjectStoreError.externalModification.localizedDescription) == true)
        #expect(await engine.requests.count == 1)
        #expect(try Data(contentsOf: manifest) == externalBytes)
        await #expect(throws: WorkflowIssue.self) { try await chat.prepareForTermination() }
        try originalManifest.write(to: manifest, options: .atomic)
        await chat.retrySave()
        #expect(chat.pendingSaveAttemptID == nil && chat.saveIssue == nil)
        #expect(chat.state.sessions.first?.attempts.first?.status == .completed)
        #expect(await engine.requests.count == 1)
        try await chat.prepareForTermination()
        try await store.close(preserveExternalChanges: true)
    }

    @Test func forkPartialCannotBorrowCompletedOriginAttempt() async throws {
        let (store, engine, chat) = try await fixture()
        let origin = try chat.newSession(); try configure(chat, session: origin)
        // A real owned directory produces retryable mkdir EACCES. A regular file
        // at this path is unsafePath and must remain a terminal protection failure.
        let obstruction = store.rootURL.appendingPathComponent("WorkflowAssets")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: obstruction.path)[.posixPermissions])
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: obstruction.path)
        try chat.updateDraft("origin", sessionID: origin)
        try await chat.send(sessionID: origin); await chat.waitForCompletion()
        try #require(chat.pendingSaveAttemptID != nil)
        #expect(chat.error == WorkflowSaveFailure(reason: ProjectStoreError.io(String(cString: strerror(EACCES))).localizedDescription).localizedDescription)
        #expect(chat.state.sessions.first?.attempts.first?.status == .partial)
        let fork = try chat.forkSession(origin)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path)
        await chat.retrySave()
        #expect(chat.state.sessions.first?.attempts.first?.status == .completed)
        #expect(chat.state.sessions.last?.attempts.first?.status == .partial)
        try chat.updateDraft("must reject partial history", sessionID: fork)
        await #expect(throws: (any Error).self) { try await chat.send(sessionID: fork) }
        #expect(await engine.requests.count == 1)
        #expect(chat.state.sessions.last?.attempts.first?.status == .partial)
        try await chat.flush(); try await store.close()
    }

    @Test func unsafeAssetDirectoryRetainsPendingAndPreservesObstructionAndPreview() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        let obstruction = store.rootURL.appendingPathComponent("WorkflowAssets")
        let original = Data("fixture obstruction".utf8)
        try original.write(to: obstruction)
        try chat.updateDraft("retain unsafe path evidence", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        #expect(chat.pendingSaveAttemptID != nil)
        #expect(chat.error?.contains(ProjectStoreError.unsafePath("WorkflowAssets").localizedDescription) == true)
        #expect(chat.state.sessions.first?.attempts.first?.status == .partial)
        #expect(chat.state.sessions.first?.attempts.first?.rawText.isEmpty == false)
        await chat.retrySave()
        #expect(chat.pendingSaveAttemptID != nil)
        #expect(await engine.requests.count == 1)
        #expect(try Data(contentsOf: obstruction) == original)
        await #expect(throws: WorkflowIssue.self) { try await chat.prepareForTermination() }
        try FileManager.default.removeItem(at: obstruction)
        await chat.retrySave()
        #expect(chat.pendingSaveAttemptID == nil && chat.saveIssue == nil)
        #expect(await engine.requests.count == 1)
        try await chat.flush(); try await store.close()
    }

    @Test func computeContentionRetainsTheOwnerReason() {
        for preparing in [true, false] {
            let issue = WorkflowIssue.presentation(for: InferenceFailure.executionBusy(preparingModel: preparing))
            #expect(issue?.code == (preparing ? "workflow.failure.modelPreparationBusy" : "workflow.failure.executionBusy"))
        }
        #expect(WorkflowIssue.presentation(for: InferenceFailure.backendFailed("other"))?.code == "workflow.failure.backendFailed")
    }

    private func historyAttachment(in store: ProjectStore) async throws -> ChatAttachment {
        let text = "Original notes · 原稿"
        let reference = try await store.publishWorkflowAsset(data: Data(text.utf8), mediaType: "text/plain",
            name: "notes.txt", operationID: "d.asset.import").record.reference
        return ChatAttachment(name: "notes.txt", reference: reference, textSnapshot: text)
    }

    @Test(arguments: [false, true]) func escapedSingleSessionExceedsLiveCapacityButIsRecoverable(_ editWhileBlocked: Bool) async throws {
        let (store, _, _) = try await fixture()
        let attachment = try await historyAttachment(in: store)
        var session = ChatSession(title: "Recovery")
        session.messages = (0..<8).map { index in
            ChatMessage(parentID: nil, role: .user, text: String(repeating: "/", count: 1_048_576 - 1024),
                        attachments: index == 0 ? [attachment] : [])
        }
        session.selectedLeafID = session.messages.first?.id
        var initial = ChatState()
        initial.sessions = [session]; initial.selectedSessionID = session.id
        initial.storageLimitBytes = 16 * 1024 * 1024
        try await store.saveChatState(initial, expectedRevision: 0)
        let chat = ChatController(store: store) { throw WorkflowIssue("No inference") }
        await chat.load()
        let draft = String(repeating: "/", count: 32_768)
        try chat.updateDraft(draft, sessionID: session.id)
        await #expect(throws: WorkflowIssue.self) { try await chat.flush() }
        try #require(chat.saveIssueCode == "project.failure.chatRecordSizeLimit")
        // Reuse the exact overflowing conversation to check the default write path.
        var unlimited = chat.state
        unlimited.storageLimitBytes = nil
        #expect(try ProjectStore.chatWrite(unlimited, after: unlimited.revision).byteCount > 16 * 1024 * 1024)
        let folder = store.rootURL.deletingLastPathComponent()
        let target = folder.appendingPathComponent("rescue.dbackup")
        let ticket = try await chat.exportSessionPackage(sessionID: session.id, to: target)
        let saved = try #require(ticket)
        #expect(saved.independentFiles)
        let raw = target.appendingPathComponent("Recovery/conversation.json")
        let decoded = try JSONDecoder().decode(ChatState.self, from: Data(contentsOf: raw))
        #expect(decoded.storageLimitBytes == initial.storageLimitBytes)
        #expect(decoded.sessions.first?.messages == session.messages)
        #expect(decoded.sessions.first?.draft == draft)
        let copy = folder.appendingPathComponent("rescue.dproject")
        _ = try await ProjectStore.restoreBackup(at: target, to: copy)
        let unrelatedRecovery = copy.appendingPathComponent("Recovery/unrelated.txt")
        try Data("private".utf8).write(to: unrelatedRecovery)
        let writable = folder.appendingPathComponent("writable.dproject")
        try await ProjectBackup.copyReadOnlyProject(at: copy, to: writable)
        #expect(!FileManager.default.fileExists(atPath: writable.appendingPathComponent("Recovery/unrelated.txt").path))
        let rescuePaths = ["Recovery/conversation.json", "Recovery/draft.txt"] + session.messages.enumerated().map {
            "Recovery/messages/\($0.offset)-\($0.element.id).txt"
        }
        for name in rescuePaths {
            let leaf = writable.appendingPathComponent(name)
            try #require(FileManager.default.fileExists(atPath: leaf.path))
            #expect(try Data(contentsOf: leaf) == Data(contentsOf: copy.appendingPathComponent(name)))
        }
        let restored = try await ProjectStore.open(at: copy)
        #expect(try await restored.workflowText(attachment.reference) == attachment.textSnapshot)
        var edit = try await restored.chatState()
        #expect(edit.storageLimitBytes == initial.storageLimitBytes)
        edit.sessions[0].draft = "edit"
        try await restored.saveChatState(edit, expectedRevision: edit.revision)
        try await restored.close()
        let check = try await ProjectStore.open(at: copy)
        #expect(try await check.chatState().sessions.first?.draft == "edit")
        let second = folder.appendingPathComponent("second.dbackup")
        let secondProject = folder.appendingPathComponent("second.dproject")
        try Data("private".utf8).write(to: copy.appendingPathComponent("Recovery/unrelated.txt"))
        let plan = try await check.backupPlan()
        _ = try await ProjectBackup.create(plan, at: second)
        _ = try await ProjectBackup.verify(at: second)
        _ = try await ProjectStore.restoreBackup(at: second, to: secondProject)
        let recovered = try await ProjectStore.open(at: secondProject)
        #expect(try await recovered.chatState().sessions.first?.draft == "edit")
        #expect(try await recovered.workflowText(attachment.reference) == attachment.textSnapshot)
        try await recovered.close()
        #expect(!FileManager.default.fileExists(atPath: secondProject.appendingPathComponent("Recovery/unrelated.txt").path))
        for name in ["Recovery/conversation.json", "Recovery/draft.txt"] {
            let expected = try Data(contentsOf: target.appendingPathComponent(name))
            #expect(try Data(contentsOf: secondProject.appendingPathComponent(name)) == expected)
        }
        let unrelated = folder.appendingPathComponent("unrelated.dproject")
        let plain = try await ProjectStore.create(at: unrelated, name: "unrelated")
        try FileManager.default.createDirectory(at: unrelated.appendingPathComponent("Recovery"), withIntermediateDirectories: false)
        try Data([1]).write(to: unrelated.appendingPathComponent("Recovery/unrelated.txt"))
        let ordinary = try await plain.backupPlan()
        #expect(!ordinary.files.contains { $0.relativePath.hasPrefix("Recovery/") })
        try await plain.close()
        let source = copy.appendingPathComponent("Recovery/conversation.json")
        let clean = try Data(contentsOf: source)
        try (Data("{\"unrelated\":true,".utf8) + clean.dropFirst()).write(to: source)
        await #expect(throws: (any Error).self) { _ = try await check.backupPlan() }
        try clean.write(to: source)
        try Data("changed".utf8).write(to: copy.appendingPathComponent("Recovery/draft.txt"))
        await #expect(throws: (any Error).self) { _ = try await check.backupPlan() }
        try await check.close()
        let damaged = folder.appendingPathComponent("damaged.dproject")
        await #expect(throws: (any Error).self) {
            try await ProjectBackup.copyReadOnlyProject(at: copy, to: damaged)
        }
        #expect(!FileManager.default.fileExists(atPath: damaged.path))
        // Only the disposable test copy is modified here. A recovery directory
        // without its metadata must not be mistaken for an ordinary empty chat.
        for name in ["conversation.json", "draft.txt"] {
            try FileManager.default.removeItem(at: writable.appendingPathComponent("Recovery/" + name))
        }
        await #expect(throws: (any Error).self) {
            try await ProjectBackup.copyReadOnlyProject(at: writable, to: damaged)
        }
        #expect(!FileManager.default.fileExists(atPath: damaged.path))
        if editWhileBlocked {
            let (entered, signal) = AsyncStream<Void>.makeStream(), release = DispatchSemaphore(value: 0)
            let blocker = Task.detached { await store.holdChatReadFixture(entered: signal, release: release) }
            defer { release.signal() }
            for await _ in entered { break }
            let loading = Task { try await chat.reloadExportedSession(saved) }
            for _ in 0..<200 where !chat.isBusy { try await Task.sleep(for: .milliseconds(2)) }
            try #require(chat.isBusy)
            try await Task.sleep(for: .milliseconds(500))
            try Data("changed".utf8).write(to: raw)
            release.signal()
            await blocker.value
            await #expect(throws: (any Error).self) { try await loading.value }
        } else {
            try Data("changed".utf8).write(to: raw)
            await #expect(throws: (any Error).self) { try await chat.reloadExportedSession(saved) }
        }
        #expect(chat.selectedSession?.draft == draft && chat.hasUnwrittenChanges)
        try await store.close()
    }

    @Test func rescueReloadKeepsAnotherUnflushedDraft() async throws {
        let (store, engine, chat) = try await fixture(freeBytes: 8192)
        let first = chat.state.sessions[0], second = chat.state.sessions[1]
        let other = "edit" + second.draft.dropFirst(4)
        let longDraft = String(repeating: "/", count: 32768)
        try chat.updateDraft(String(other), sessionID: second.id)
        try chat.updateDraft(longDraft, sessionID: first.id)
        await #expect(throws: WorkflowIssue.self) { try await chat.flush() }
        let disk = try await store.chatState()
        #expect(disk.sessions[1] == second)
        let dest = store.rootURL.deletingLastPathComponent().appendingPathComponent("selected.dbackup")
        let receipt = try #require(try await chat.exportSessionPackage(sessionID: first.id, to: dest))
        try await chat.reloadExportedSession(receipt)
        #expect(!chat.hasUnwrittenChanges && chat.saveIssue == nil)
        #expect(await engine.requests.isEmpty)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let recovered = try await reopened.chatState()
        #expect(recovered.sessions[0] == first)
        #expect(recovered.sessions[1].draft == other)
        #expect(recovered.sessions.dropFirst(2) == disk.sessions.dropFirst(2))
        try await reopened.close()
        let project = dest.deletingLastPathComponent().appendingPathComponent("from-rescue.dproject")
        _ = try await ProjectStore.restoreBackup(at: dest, to: project)
        let copy = try await ProjectStore.open(at: project)
        let exported = try await copy.chatState()
        #expect(exported.sessions.count == 1 && exported.sessions.first?.draft == longDraft)
        try await copy.close()
    }

    @Test func failedRevocationMustNotRestoreAutomaticSearch() async throws {
        let (store, _, _) = try await fixture()
        var state = ChatState()
        var options = ChatWebOptions()
        options.allowed = true; options.automaticSearch = true
        state.sessions = [ChatSession(title: "Network"), ChatSession(title: "History")]
        state.sessions[0].webOptions = options
        let id = state.sessions[0].id
        state.selectedSessionID = id
        try fillChatStorageForTest(&state, after: 0, paddingSession: 1)
        try await store.saveChatState(state, expectedRevision: 0)
        let live = ChatController(store: store) { throw WorkflowIssue("Unexpected request") }
        await live.load()
        try live.setWebOptions(options, sessionID: id)
        try await live.flush()
        options.allowed = false; options.automaticSearch = false
        try live.setWebOptions(options, sessionID: id)
        await #expect(throws: WorkflowIssue.self) { try await live.flush() }
        try #require(live.saveIssueCode == "project.failure.chatRecordSizeLimit")
        #expect(live.selectedSession?.webOptions?.allowed == false)
        let target = store.rootURL.deletingLastPathComponent().appendingPathComponent("revocation.dbackup")
        let ticket = try await live.exportSessionPackage(sessionID: id, to: target)
        try await live.reloadExportedSession(try #require(ticket))
        try await live.prepareForTermination()
        #expect(live.selectedSession?.webOptions?.allowed == false)
        try await store.close()
        let next = try await ProjectStore.open(at: store.rootURL)
        let cold = ChatController(store: next) { throw WorkflowIssue("Unexpected request") }
        await cold.load()
        #expect(cold.selectedSession?.webOptions?.allowed == false)
        #expect(cold.selectedSession?.webOptions?.automaticSearch == false)
        try await next.close()
    }

    @Test func importedPresetCannotChangeModelFamily() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession()
        try configure(chat, session: id)
        try chat.setSystemPrompt("keep", sessionID: id)
        var node = try #require(chat.selectedSession?.configuration)
        let profiles = try TextModelProfiles.registeredVLM()
        let other = try #require(profiles.first { $0.operationID == WorkflowModelRoutes.qwen38 })
        for revision in [other.revision, String(repeating: "0", count: 40)] {
            node.parameters["modelID"] = .text("text:" + revision)
            try chat.importPresets(ChatPresetFile.encode([.init(name: "legacy", prompt: "copy me", configuration: node)]))
            let preset = try #require(chat.state.presets.last)
            let before = chat.state
            #expect(throws: WorkflowIssue.self) { try chat.applyPreset(preset.id, sessionID: id) }
            #expect(chat.state == before)
            #expect(await engine.requests.isEmpty)
        }
        try await store.close()
    }


    @Test func chatByteLimitKeepsDraftRecoverable() async throws {
        let (store, engine, _) = try await fixture()
        var value = ChatState()
        value.sessions = (0..<16).map { _ in ChatSession(title: "Session") }
        value.selectedSessionID = value.sessions[15].id
        let id = try #require(value.selectedSessionID)
        let block = String(repeating: "x", count: 1_048_576)
        for index in 0..<15 { value.sessions[index].draft = block }
        let limit = 16 * 1024 * 1024
        value.storageLimitBytes = limit
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let room = limit - (try ProjectStore.chatWrite(value, after: 0)).byteCount
        try #require(room > 1 && room < block.utf8.count)
        value.sessions[15].draft = String(block.prefix(room - 1))
        #expect(try ProjectStore.chatWrite(value, after: 0).byteCount == limit - 1)
        let below = try await store.saveChatState(value, expectedRevision: 0)
        value.sessions[15].draft.append("a")
        #expect(try encoder.encode(value).count == limit)
        #expect(try ProjectStore.chatWrite(value, after: below).byteCount == limit)
        let atLimit = try await store.saveChatState(value, expectedRevision: below)
        let chat = ChatController(store: store) { throw WorkflowIssue("Unexpected dispatch") }
        await chat.load()
        let fullBackup = store.rootURL.deletingLastPathComponent().appendingPathComponent("full.dbackup")
        let manual = try #require(try await chat.exportSessionPackage(sessionID: id, to: fullBackup))
        #expect(!manual.needsReload && !manual.independentFiles && !manual.isDetached)
        #expect(try await store.chatState() == chat.state)
        #expect(throws: WorkflowIssue.self) { try chat.newSession() }
        #expect(throws: WorkflowIssue.self) { try chat.forkSession(id) }
        #expect(chat.state.selectedSessionID == id && chat.state.sessions.count == 16)
        try chat.updateDraft(value.sessions[15].draft + "!", sessionID: id)
        #expect(throws: WorkflowIssue.self) { try chat.selectSession(value.sessions[0].id) }
        #expect(throws: WorkflowIssue.self) { try chat.setDeleted(true, sessionID: id) }
        #expect(chat.state.selectedSessionID == id)
        await #expect(throws: WorkflowIssue.self) { try await chat.flush() }
        #expect(chat.saveIssueCode == "project.failure.chatRecordSizeLimit")
        #expect(try await store.chatState().revision == atLimit)
        #expect(chat.selectedSession?.draft.last == "!")
        let base = store.rootURL.deletingLastPathComponent()
        let backup = base.appendingPathComponent(UUID().uuidString + ".dbackup")
        let destination = base.appendingPathComponent(UUID().uuidString + ".dproject")
        try await chat.exportSessionPackage(sessionID: id, to: backup)
        _ = try await ProjectBackup.verify(at: backup)
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination)
        let recovery = try await restored.chatState()
        #expect(recovery.storageLimitBytes == limit)
        #expect(recovery.sessions.count == 1 && recovery.sessions.first?.draft == chat.selectedSession?.draft)
        try await restored.close()
        #expect(chat.saveIssue != nil && chat.hasUnwrittenChanges)
        #expect(try await store.chatState().revision == atLimit)
        try chat.updateDraft("kept", sessionID: id)
        try await chat.flush()
        try await chat.prepareForBackup()
        try await chat.prepareForTermination()
        #expect(chat.saveIssue == nil && !chat.hasUnwrittenChanges)
        #expect(try await store.chatState().sessions.last?.draft == "kept")
        #expect(await engine.requests.isEmpty)
        try await store.close()
    }

    @Test func tenthRevisionHasOneLessByteWhileNinthIsWriting() async throws {
        let (store, _, _) = try await fixture()
        var filled = ChatState()
        filled.sessions = [ChatSession(title: "History"), ChatSession(title: "History")]
        let id = filled.sessions[0].id
        filled.selectedSessionID = id
        try fillChatStorageForTest(&filled, after: 7, paddingSession: 1, leaving: 2)
        for revision in UInt64(0)..<7 { try await store.saveChatState(ChatState(), expectedRevision: revision) }
        try await store.saveChatState(filled, expectedRevision: 7)
        let chat = ChatController(store: store) { throw WorkflowIssue("Unexpected dispatch") }
        await chat.load()
        let (entered, signal) = AsyncStream<Void>.makeStream(), release = DispatchSemaphore(value: 0)
        let blocker = Task.detached { await store.holdChatReadFixture(entered: signal, release: release) }
        defer { release.signal() }
        for await _ in entered { break }
        try chat.updateDraft("a", sessionID: id)
        let writing = Task { try await chat.flush() }
        for _ in 0..<200 where chat.writingRevision == nil { try await Task.sleep(for: .milliseconds(2)) }
        try #require(chat.writingRevision == 9)
        #expect(throws: WorkflowIssue.self) { try chat.setSystemPrompt("x", sessionID: id) }
        #expect(chat.selectedSession?.systemPrompt == "")
        release.signal()
        await blocker.value
        try await writing.value
        var last = try await store.chatState()
        #expect(last.revision == 9)
        // Revision 10 uses the final available byte. Retry of a published write must not append revision 11.
        last.sessions[0].draft = "b"
        let exact = last
        await #expect(throws: WorkflowIssue.self) {
            _ = try await store.saveChatState(exact, expectedRevision: 9, afterPublication: { throw WorkflowIssue("sync") })
        }
        #expect(try await store.saveChatState(exact, expectedRevision: 9) == 10)
        try await store.close()
    }

    @Test func r5ManifestConflictProtectsBothSidecars() async throws {
        let (store, _, _) = try await fixture()
        let chat = try await store.chatState()
        let quick = try await store.quickCreationState()
        let url = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        var other = await store.snapshot()
        other.name += " changed"
        let bytes = try ProjectFiles.manifestData(other)
        try bytes.write(to: url, options: .atomic)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveChatState(chat, expectedRevision: chat.revision)
        }
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(quick, expectedRevision: quick.revision)
        }
        #expect(try await store.chatState() == chat)
        #expect(try await store.quickCreationState() == quick)
        #expect(try Data(contentsOf: url) == bytes)
        try await store.close(preserveExternalChanges: true)
    }

    // An exported copy alone must not unblock close. Confirmation must let the
    // ordinary ProjectSession path drain without writing either source file.
    @Test func r5ConfirmedChatRescueAllowsProjectClose() async throws {
        let suite = "D.Rescue." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: ChatFixtureEngine(), backendID: "fixture", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings)
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        await owner.createProject(at: root.appendingPathComponent("Original.dproject"))
        await owner.enableProjectQuick()
        let chat = try #require(owner.chat)
        let id = try chat.newSession(initialDraft: "saved")
        try await chat.flush()
        let url = chat.store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let sidecar = chat.store.rootURL.appendingPathComponent("quick-chat.json")
        let original = try Data(contentsOf: sidecar)
        var manifest = await chat.store.snapshot()
        manifest.name = "Other writer"
        let external = try ProjectFiles.manifestData(manifest)
        try external.write(to: url, options: .atomic)
        try chat.updateDraft("rescue this draft", sessionID: id)
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.flush() }
        let backup = root.appendingPathComponent("draft.dbackup")
        let ticket = try await chat.exportSessionPackage(sessionID: id, to: backup)
        let receipt = try #require(ticket)
        #expect(receipt.needsReload && !receipt.independentFiles)
        #expect(await owner.requestClose() == false)
        #expect(chat.hasUnwrittenChanges && chat.saveIssue != nil)
        var edited = try r51DiskChat(sidecar)
        edited.sessions[0].draft = "other writer, same revision"
        let changed = try JSONEncoder().encode(edited)
        try changed.write(to: sidecar, options: .atomic)
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.reloadExportedSession(receipt) }
        #expect(try Data(contentsOf: sidecar) == changed)
        try original.write(to: sidecar, options: .atomic)
        let moved = root.appendingPathComponent("moved.dbackup")
        try FileManager.default.moveItem(at: backup, to: moved)
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSession(receipt) }
        #expect(chat.selectedSession?.draft == "rescue this draft" && chat.hasUnwrittenChanges)
        try FileManager.default.moveItem(at: moved, to: backup)
        try await chat.reloadExportedSession(receipt)
        #expect(chat.selectedSession?.draft == "saved" && !chat.hasUnwrittenChanges && chat.saveIssue == nil)
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSession(receipt) }
        #expect(await owner.requestClose())
        #expect(owner.currentStore == nil)
        #expect(try Data(contentsOf: url) == external)
        #expect(try Data(contentsOf: sidecar) == original)
    }

    // R5.1 A01–03/A06. Read the file independently of the live controller and store cache.
    private func r51DiskChat(_ file: URL) throws -> ChatState {
        let fd = try ProjectFiles.openDirectory(file.deletingLastPathComponent())
        defer { Darwin.close(fd) }
        return try ChatLedger.decode(Data(contentsOf: file), in: fd).state
    }

    private func r51CheckCopy(_ backup: URL, sessionID: UUID, draft: String,
                              verify: (ProjectStore, ChatSession) async throws -> Void) async throws {
        let destination = backup.deletingPathExtension().appendingPathExtension("dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let copy = try await ProjectStore.open(at: destination)
        let editor = ChatController(store: copy) { throw WorkflowIssue("Unexpected recovery inference") }
        await editor.load()
        try #require(editor.state.sessions.map(\.id) == [sessionID])
        let session = try #require(editor.selectedSession)
        try #require(session.draft == draft)
        try await verify(copy, session)
        let continuation = draft + " · continued in " + backup.lastPathComponent
        try editor.updateDraft(continuation, sessionID: sessionID)
        try await editor.flush()
        try await editor.prepareForTermination()
        try await copy.close()

        let reopened = try await ProjectStore.open(at: destination)
        let state = try await reopened.chatState()
        try #require(state.sessions.map(\.id) == [sessionID])
        #expect(state.sessions[0].draft == continuation)
        try await verify(reopened, state.sessions[0])
        try await reopened.close()
    }

    @Test func r51NormalAnswerAndRealDraftAutosave() async throws {
        let (store, engine, chat) = try await fixture()
        let b = try chat.newSession(initialDraft: "saved B")
        let a = try chat.newSession()
        try configure(chat, session: a)
        let gate = ChatOutcomeGate()
        await engine.setCompletionGate(gate)
        await engine.setReply("normal answer A")
        try chat.updateDraft("question A", sessionID: a)
        try await chat.send(sessionID: a)
        await gate.waitSubmitted()
        defer { Task { await gate.release() } }
        try await chat.flush()
        let file = store.rootURL.appendingPathComponent("quick-chat.json")
        let baseline = try r51DiskChat(file)
        try #require(baseline.selectedSessionID == a)
        let attempt = try #require(baseline.sessions.first { $0.id == a }?.attempts.first)
        #expect(attempt.output == nil && attempt.status != .completed)
        try chat.selectSession(b)
        let draft = "B saved automatically before A completes"
        try chat.updateDraft(draft, sessionID: b)
        // No flush or completion here. Only the production autosave can advance B.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try r51DiskChat(file).sessions.first(where: { $0.id == b })?.draft == draft { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let autosaved = try r51DiskChat(file)
        try #require(autosaved.revision > baseline.revision)
        try #require(autosaved.sessions.first(where: { $0.id == b })?.draft == draft)
        #expect(chat.activeSessionID == a && chat.isRunning)
        await gate.release()
        await chat.waitForCompletion()
        try await chat.prepareForTermination()
        #expect(chat.saveIssue == nil && chat.pendingSaveAttemptID == nil && !chat.hasUnwrittenChanges)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let saved = try await reopened.chatState()
        #expect(saved.revision > autosaved.revision)
        #expect(saved.sessions.first(where: { $0.id == b })?.draft == draft)
        let result = try #require(saved.sessions.first { $0.id == a }?.attempts.first)
        #expect(result.id == attempt.id && result.status == .completed)
        let output = try #require(result.output)
        #expect(try await reopened.workflowText(output) == "normal answer A")
        #expect(await engine.requests.count == 1)
        try await reopened.close()
    }

    enum R51Conflict: CaseIterable, Sendable {
        case singleSession, stayOnA, selectB, editB
    }

    @Test(arguments: R51Conflict.allCases)
    func r51PendingAnswerRecovery(_ scenario: R51Conflict) async throws {
        try await exercisePendingRecovery(scenario, owner: nil)
    }

    @Test func r51PendingAnswerProjectTermination() async throws {
        let suite = "D.R51.Pending." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = ChatFixtureEngine()
        let owner = ProjectSession(sessionFactory: { _ in
            let model = WorkflowModelAdapter(kind: .text, modelRevision: "fixture",
                operationID: WorkflowModelRoutes.qwen35, title: "Fixture", backendID: "fixture.text",
                textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                      profile: TextExecutionCapability.qwen35VLMProfile),
                validateModel: { .init(directory: $0, revision: "fixture") })
            return WorkbenchSession(engine: engine, backendID: "fixture", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text", modelAdapters: [model])
        }, settings: settings)
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent(suite)
        let model = root.appendingPathComponent("Model")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        await owner.createProject(at: root.appendingPathComponent("Pending.dproject"))
        await owner.enableProjectQuick()
        _ = try await owner.registerExplicitModel(at: model, kind: .text)
        try await exercisePendingRecovery(.editB, owner: owner, projectEngine: engine)
    }

    private func exercisePendingRecovery(_ scenario: R51Conflict, owner: ProjectSession?,
                                         projectEngine: ChatFixtureEngine? = nil) async throws {
        let interrupt: @Sendable (URL, WorkflowStoreCheckpoint) throws -> Void = { url, checkpoint in
            guard case .manifestPublished = checkpoint else { return }
            var external = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: url))
            external.name = "R51 concurrent writer"
            try ProjectFiles.manifestData(external).write(to: url, options: .atomic)
            throw WorkflowIssue("R51 interrupted after answer publication")
        }
        let (store, engine, chat): (ProjectStore, ChatFixtureEngine, ChatController)
        if let owner {
            store = try #require(owner.currentStore)
            chat = try #require(owner.chat)
            engine = try #require(projectEngine)
        } else {
            (store, engine, chat) = try await fixture(publicationCheckpoint: interrupt)
        }
        let folder = store.rootURL.deletingLastPathComponent()
        let url = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let sidecar = store.rootURL.appendingPathComponent("quick-chat.json")
        let savedB = "B before question"
        let editedB = "B only in memory · 未落盘 👩🏽‍🎨"
        let bID: UUID?
        if scenario == .singleSession { bID = nil }
        else { bID = try chat.newSession(initialDraft: savedB) }
        let aID = try chat.newSession()
        try configure(chat, session: aID)
        let notes = try await historyAttachment(in: store)
        _ = try await chat.addAttachment(notes.reference, name: notes.name, sessionID: aID)
        let answer = "Answer A · 原稿 e\u{301}"
        let gate = ChatOutcomeGate()
        await engine.setCompletionGate(gate)
        await engine.setReply(answer)
        try chat.updateDraft("A · read my notes", sessionID: aID)
        try await chat.send(sessionID: aID)
        defer { Task { await gate.release() } }
        let deadline = ContinuousClock.now + .seconds(5)
        while await engine.requests.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await engine.requests.count == 1)
        await gate.waitSubmitted()
        if owner != nil {
            // Test-only lookup of this project's active service. Do not expose a
            // fault-injection API on the application's project owner.
            let live = try #require(Mirror(reflecting: chat).descendant("services") as? WorkflowServices)
            try #require(live.store === store)
            live.publicationCheckpoint = { try interrupt(url, $0) }
        }
        try await chat.flush()
        let baseline = try Data(contentsOf: sidecar)
        let disk = try r51DiskChat(sidecar)
        try #require(disk.selectedSessionID == aID)
        let running = try #require(disk.sessions.first { $0.id == aID }?.attempts.first)
        try #require(running.output == nil && running.status != .completed)
        let before = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: url))
        if let bID {
            try #require(disk.sessions.first(where: { $0.id == bID })?.draft == savedB)
            if scenario == .selectB || scenario == .editB { try chat.selectSession(bID) }
            if scenario == .editB { try chat.updateDraft(editedB, sessionID: bID) }
        }
        let selected: UUID? = (scenario == .selectB || scenario == .editB) ? bID : aID
        try #require(chat.activeSessionID == aID && chat.state.selectedSessionID == selected)
        try #require(try Data(contentsOf: sidecar) == baseline)
        await gate.release()
        await chat.waitForCompletion()

        let external = try Data(contentsOf: url)
        let manifest = try JSONDecoder().decode(ProjectManifest.self, from: external)
        try #require(manifest.name == "R51 concurrent writer" && manifest.revision > before.revision)
        let asset = try #require(manifest.assets.last)
        let bytes = try Data(contentsOf: store.rootURL.appendingPathComponent(asset.relativePath))
        try #require(try Data(WorkflowTextResponseFile.decodeContent(bytes).rawText.utf8) == Data(answer.utf8))
        // An autosaved selection or draft would invalidate this particular reproduction.
        try #require(try Data(contentsOf: sidecar) == baseline)
        try #require(try r51DiskChat(sidecar).revision == disk.revision)
        try #require(chat.saveIssueCode == "files.error.projectChanged")
        let pending = try #require(chat.pendingSaveAttemptID)
        try #require(pending == running.id && running.sessionID == aID)
        #expect(await engine.requests.count == 1)

        func checkRetained() throws {
            try #require(chat.hasUnwrittenChanges && chat.pendingSaveAttemptID == pending)
            try #require(chat.state.selectedSessionID == selected)
            let local = try #require(chat.state.sessions.first { $0.id == aID }?.attempts.first)
            try #require(local.id == pending && local.rawText == answer)
            try #require(chat.hasUnsavedResult(pending))
            if let bID {
                let draft = try #require(chat.state.sessions.first { $0.id == bID }?.draft)
                try #require(draft == (scenario == .editB ? editedB : savedB))
            }
            try #require(try Data(contentsOf: url) == external)
            try #require(try Data(contentsOf: sidecar) == baseline)
        }
        try checkRetained()
        let ids = try await chat.conflictRecoverySessions()
        #expect(ids == (scenario == .editB ? [aID] + [bID].compactMap { $0 } : [aID]))
        let aURL = folder.appendingPathComponent("A.dbackup")
        let bURL = folder.appendingPathComponent("B.dbackup")
        let a = try #require(try await chat.exportSessionPackage(sessionID: aID, to: aURL))
        #expect(a.needsReload && !a.independentFiles)
        await #expect(throws: (any Error).self) { try await chat.prepareForTermination() }
        try checkRetained()
        if scenario == .editB {
            await #expect(throws: (any Error).self) { try await chat.reloadExportedSession(a) }
            try checkRetained()
            let second = try #require(bID)
            let b = try #require(try await chat.exportSessionPackage(sessionID: second, to: bURL, following: a))
            #expect(b.needsReload && !b.independentFiles)
            try checkRetained()
            try await chat.reloadExportedSessions([a, b])
        } else {
            try await chat.reloadExportedSession(a)
        }
        #expect(chat.pendingSaveAttemptID == nil && chat.saveIssue == nil && !chat.hasUnwrittenChanges)
        #expect(chat.state.sessions.first(where: { $0.id == aID })?.attempts.first?.status == .interrupted)
        try await chat.prepareForTermination()
        if let owner {
            try #require(await owner.requestClose())
            try #require(owner.currentStore == nil)
        } else {
            try await store.close(preserveExternalChanges: true)
        }
        #expect(try Data(contentsOf: url) == external)
        #expect(try Data(contentsOf: sidecar) == baseline)
        let original = try await ProjectStore.open(at: store.rootURL)
        #expect(await original.snapshot().name == "R51 concurrent writer")
        #expect(try await original.chatState() == disk)
        try await original.close()

        try await r51CheckCopy(aURL, sessionID: aID, draft: "") { copy, session in
            let saved = try #require(session.attempts.first)
            #expect(saved.id == pending && saved.status == .completed)
            #expect(saved.rawText.utf8.elementsEqual(answer.utf8))
            let output = try #require(saved.output)
            #expect(output.assetID == asset.id && output.sha256 == AssetLocationFiles.hash(bytes))
            #expect(try await copy.workflowData(output) == bytes)
            let attachment = try #require(session.messages.first?.attachments.first)
            #expect(attachment.reference == notes.reference)
            #expect(try await copy.workflowText(attachment.reference) == notes.textSnapshot)
        }
        if scenario == .editB {
            let second = try #require(bID)
            try await r51CheckCopy(bURL, sessionID: second, draft: editedB) { _, session in
                #expect(session.messages.isEmpty && session.attempts.isEmpty)
            }
        }
        #expect(await engine.requests.count == 1)
    }

    // Exercise the project's own controller and termination path independently of the
    // injected WorkflowServices above. Both local edits must survive a refused close.
    @Test func r51ProjectCloseRequiresBothDraftReceipts() async throws {
        let suite = "D.R51.Close." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let engine = ChatFixtureEngine()
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: engine, backendID: "fixture", status: {
                .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
            }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings)
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Original.dproject")
        await owner.createProject(at: source)
        await owner.enableProjectQuick()
        let chat = try #require(owner.chat)
        let bID = try chat.newSession(initialDraft: "saved B")
        let aID = try chat.newSession(initialDraft: "saved A")
        try await chat.flush()
        let url = source.appendingPathComponent(ProjectStore.manifestFilename)
        let sidecar = source.appendingPathComponent("quick-chat.json")
        let baseline = try Data(contentsOf: sidecar)
        var manifest = await chat.store.snapshot()
        manifest.name = "R51 external project"
        let external = try ProjectFiles.manifestData(manifest)
        try external.write(to: url, options: .atomic)
        try chat.updateDraft("local A", sessionID: aID)
        try chat.selectSession(bID)
        try chat.updateDraft("local B", sessionID: bID)
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.flush() }
        let aURL = folder.appendingPathComponent("A.dbackup")
        let bURL = folder.appendingPathComponent("B.dbackup")
        let a = try #require(try await chat.exportSessionPackage(sessionID: aID, to: aURL))
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSession(a) }
        try #require(await owner.requestClose() == false)
        try #require(owner.currentStore != nil && owner.chat === chat)
        try #require(chat.state.sessions.first(where: { $0.id == aID })?.draft == "local A")
        try #require(chat.state.sessions.first(where: { $0.id == bID })?.draft == "local B")
        let b = try #require(try await chat.exportSessionPackage(sessionID: bID, to: bURL, following: a))
        await #expect(throws: (any Error).self) { try await chat.prepareForTermination() }
        #expect(chat.hasUnwrittenChanges && chat.saveIssue != nil)
        #expect(try Data(contentsOf: url) == external)
        #expect(try Data(contentsOf: sidecar) == baseline)
        try await chat.reloadExportedSessions([a, b])
        #expect(!chat.hasUnwrittenChanges && chat.saveIssue == nil)
        try await chat.prepareForTermination()
        try #require(await owner.requestClose())
        try #require(owner.currentStore == nil)
        #expect(try Data(contentsOf: url) == external)
        #expect(try Data(contentsOf: sidecar) == baseline)
        let original = try await ProjectStore.open(at: source)
        #expect(await original.snapshot().name == manifest.name)
        let disk = try await original.chatState()
        #expect(disk.sessions.first(where: { $0.id == aID })?.draft == "saved A")
        #expect(disk.sessions.first(where: { $0.id == bID })?.draft == "saved B")
        try await original.close()
        try await r51CheckCopy(aURL, sessionID: aID, draft: "local A") { _, _ in }
        try await r51CheckCopy(bURL, sessionID: bID, draft: "local B") { _, _ in }
        #expect(await engine.requests.isEmpty)
    }

    // S01/S03: replace the just-renamed manifest before the answer publisher returns.
    // Only the post-rename failure has a frozen, published asset to rescue.
    @Test(arguments: [false, true])
    func r5PendingAnswerRequiresPublishedManifest(_ published: Bool) async throws {
        let (store, engine, chat) = try await fixture(publicationCheckpoint: { url, checkpoint in
            switch (published, checkpoint) {
            case (true, .manifestPublished), (false, .beforeManifest): break
            default: return
            }
            var external = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: url))
            external.name = "Concurrent editor"
            try ProjectFiles.manifestData(external).write(to: url, options: .atomic)
            throw WorkflowIssue("Injected publication failure")
        })
        let other = try chat.newSession(title: "Unrelated")
        let id = try chat.newSession()
        try configure(chat, session: id)
        let text = "published answer e\u{301}"
        await engine.setReply(text)
        try await chat.sendAfterDraft("question", sessionID: id)
        let attempt = try #require(chat.pendingSaveAttemptID)
        #expect(chat.selectedSession?.attempts.first?.id == attempt)
        #expect(chat.saveIssueCode == "files.error.projectChanged")
        let url = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let external = try Data(contentsOf: url)
        let manifest = try JSONDecoder().decode(ProjectManifest.self, from: external)
        #expect(manifest.name == "Concurrent editor")
        let folder = url.deletingLastPathComponent().deletingLastPathComponent()
        let backup = folder.appendingPathComponent("answer.dbackup")
        await #expect(throws: (any Error).self) { _ = try await chat.exportSessionPackage(sessionID: other, to: backup) }
        if !published {
            await #expect(throws: (any Error).self) { _ = try await chat.exportSessionPackage(sessionID: id, to: backup) }
            #expect(!FileManager.default.fileExists(atPath: backup.path))
            #expect(chat.pendingSaveAttemptID == attempt && chat.hasUnwrittenChanges)
        } else {
            let original = try await store.chatState()
            let answer = try #require(manifest.assets.last)
            let file = store.rootURL.appendingPathComponent(answer.relativePath)
            let bytes = try Data(contentsOf: file)
            try Data("wrong answer".utf8).write(to: file, options: .atomic)
            await #expect(throws: (any Error).self) { _ = try await chat.exportSessionPackage(sessionID: id, to: backup) }
            #expect(chat.pendingSaveAttemptID == attempt && !FileManager.default.fileExists(atPath: backup.path))
            try bytes.write(to: file, options: .atomic)
            let ticket = try await chat.exportSessionPackage(sessionID: id, to: backup)
            let receipt = try #require(ticket)
            #expect(receipt.needsReload && !receipt.independentFiles)
            #expect(chat.pendingSaveAttemptID == attempt && chat.hasUnwrittenChanges)
            await #expect(throws: (any Error).self) { try await chat.prepareForTermination() }
            await #expect(throws: (any Error).self) { try await chat.retireArchivedSession(receipt) }
            let restoredURL = folder.appendingPathComponent("independent.dproject")
            _ = try await ProjectStore.restoreBackup(at: backup, to: restoredURL)
            let restored = try await ProjectStore.open(at: restoredURL)
            var state = try await restored.chatState()
            #expect(state.sessions.map(\.id) == [id])
            let saved = try #require(state.sessions.first?.attempts.first)
            let output = try #require(saved.output)
            #expect(saved.id == attempt && saved.status == .completed)
            #expect(output.assetID == answer.id && output.sha256 == AssetLocationFiles.hash(bytes))
            #expect(try await restored.workflowAssets(forStepID: attempt) == [output])
            let recovered = try await restored.workflowText(output)
            #expect(recovered.utf8.elementsEqual(text.utf8))
            state.sessions[0].draft = "continue"
            try await restored.saveChatState(state, expectedRevision: state.revision)
            try await restored.close()
            let reopened = try await ProjectStore.open(at: restoredURL)
            #expect(try await reopened.chatState().sessions.first?.draft == "continue")
            try await reopened.close()
            try await chat.reloadExportedSession(receipt)
            #expect(chat.pendingSaveAttemptID == nil && chat.saveIssue == nil && !chat.hasUnwrittenChanges)
            #expect(chat.selectedSession?.attempts.first?.status == .interrupted)
            #expect(try await store.chatState() == original)
            try await chat.prepareForTermination()
        }
        #expect(await engine.requests.count == 1)
        try await store.close(preserveExternalChanges: true)
        #expect(try Data(contentsOf: url) == external)
    }

    enum ManifestScenario: CaseIterable, Sendable { case normal, interrupted, externallyEdited }

    @Test(arguments: ManifestScenario.allCases)
    func recoverPublishedOversizedAnswerWithoutResubmitting(_ scenario: ManifestScenario) async throws {
        // Even a single stored copy of the completed 64 KiB answer must overflow.
        let (owner, runtime, live) = try await fixture(freeBytes: 32 * 1024)
        let id = try #require(live.selectedSession?.id)
        try configure(live, session: id)
        let text = String(repeating: "y", count: 65_536)
        await runtime.setReply(text)
        try await live.sendAfterDraft("test", sessionID: id)
        try #require(live.saveIssueCode == "project.failure.chatRecordSizeLimit")
        #expect(live.pendingSaveAttemptID == nil)
        let output = try #require(live.selectedSession?.attempts.first?.output)
        let original = try await owner.chatState()
        #expect(try live.exportSelectedPath(sessionID: id).contains(text))
        let folder = owner.rootURL.deletingLastPathComponent()
        let backup = folder.appendingPathComponent("saved.dbackup")
        if scenario != .normal {
            let manifest = await owner.snapshot()
            let failure = WorkflowIssue("manifest ENOSPC")
            if scenario == .interrupted {
                await #expect(throws: failure) {
                    try await owner.checkManifestInterruption(manifest, beforeWrite: { throw failure })
                }
                try await owner.flush()
                #expect(await owner.snapshot() == manifest)
            }
            await #expect(throws: failure) {
                try await owner.checkManifestAfterRename(manifest, failure: { throw failure })
            }
            if scenario == .externallyEdited {
                let url = owner.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
                var changed = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: url))
                #expect(changed.revision == manifest.revision + 1)
                changed.name = "External edit"
                let external = try ProjectFiles.manifestData(changed)
                try external.write(to: url, options: .atomic)
                let ticket = try await live.exportSessionPackage(sessionID: id, to: backup)
                let receipt = try #require(ticket)
                #expect(receipt.needsReload && !receipt.independentFiles)
                await #expect(throws: (any Error).self) { try await live.retireArchivedSession(receipt) }
                #expect(try Data(contentsOf: url) == external)
                _ = try await ProjectBackup.verify(at: backup)
                let independent = folder.appendingPathComponent("local.dproject")
                _ = try await ProjectStore.restoreBackup(at: backup, to: independent)
                let rescued = try await ProjectStore.open(at: independent)
                var editable = try await rescued.chatState()
                #expect(editable.sessions.first?.attempts.first?.output == output)
                #expect(try await rescued.workflowText(output) == text)
                editable.sessions[0].draft = "continue independently"
                _ = try await rescued.saveChatState(editable, expectedRevision: editable.revision)
                try await rescued.close()
                let resumed = try await ProjectStore.open(at: independent)
                #expect(try await resumed.chatState().sessions[0].draft == "continue independently")
                let second = folder.appendingPathComponent("again.dbackup")
                _ = try await resumed.createBackup(at: second)
                try await resumed.close()
                let last = folder.appendingPathComponent("again.dproject")
                _ = try await ProjectStore.restoreBackup(at: second, to: last)
                let checked = try await ProjectStore.open(at: last)
                #expect(try await checked.workflowText(output) == text)
                #expect(try await checked.chatState().sessions[0].draft == "continue independently")
                try await checked.close()
                #expect(await owner.snapshot() == manifest)
                #expect(try await owner.chatState() == original)
                #expect(live.hasUnwrittenChanges && live.saveIssueCode == "project.failure.chatRecordSizeLimit")
                // A reading copy can still be published without committing to the conflicted project.
                let session = try #require(live.selectedSession)
                let exportID = UUID()
                _ = try await owner.exportChatHTML(session, leafID: #require(session.selectedLeafID),
                    exportID: exportID, directory: folder, name: "answer")
                let html = folder.appendingPathComponent("answer-\(exportID.uuidString).dexport/conversation.html")
                #expect(try String(contentsOf: html, encoding: .utf8).contains(text))
                #expect(await runtime.requests.count == 1)
                try await live.reloadExportedSession(receipt)
                #expect(!live.hasUnwrittenChanges && live.saveIssue == nil)
                try await live.prepareForTermination()
                #expect(try await owner.chatState() == original)
                try await owner.close(preserveExternalChanges: true)
                #expect(try Data(contentsOf: url) == external)
                let other = try await ProjectStore.open(at: owner.rootURL)
                #expect(await other.snapshot().name == "External edit")
                var alternate = try await other.chatState()
                alternate.sessions[0].draft = "external continuation"
                _ = try await other.saveChatState(alternate, expectedRevision: alternate.revision)
                try await other.close()
                let verified = try await ProjectStore.open(at: owner.rootURL)
                #expect(try await verified.chatState().sessions[0].draft == "external continuation")
                try await verified.close()
                #expect(await runtime.requests.count == 1)
                return
            }
        }
        let destination = folder.appendingPathComponent("restored.dproject")
        let ticket = try await live.exportSessionPackage(sessionID: id, to: backup)
        _ = try await ProjectBackup.verify(at: backup)
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination)
        let snapshot = try await restored.chatState()
        #expect(snapshot.sessions.count == 1)
        #expect(snapshot.sessions.first?.attempts.first?.output == output)
        #expect(try await restored.workflowText(output) == text)
        #expect(try await owner.chatState() == original)
        #expect(live.saveIssue != nil && live.hasUnwrittenChanges)
        #expect(await runtime.requests.count == 1)
        try await restored.close()
        await #expect(throws: (any Error).self) { try await live.prepareForTermination() }
        try await live.reloadExportedSession(try #require(ticket))
        try await live.prepareForTermination()
        #expect(await runtime.requests.count == 1)
        #expect(!live.hasUnwrittenChanges && live.saveIssue == nil)
        let recovered = live.state
        try await owner.close()
        let reopened = try await ProjectStore.open(at: owner.rootURL)
        #expect(try await reopened.chatState() == recovered)
        try await reopened.close()
    }

    /// Exporting a conversation that cannot be saved schedules another automatic save. Reloading
    /// while that write is still running must wait for it, not report a changed conversation.
    @Test func reloadingAnExportedSessionWaitsForTheAutomaticSaveInProgress() async throws {
        let (owner, runtime, live) = try await fixture(freeBytes: 32 * 1024)
        let id = try #require(live.selectedSession?.id)
        try configure(live, session: id)
        await runtime.setReply(String(repeating: "y", count: 65_536))
        try await live.sendAfterDraft("test", sessionID: id)
        try #require(live.saveIssueCode == "project.failure.chatRecordSizeLimit")
        let backup = owner.rootURL.deletingLastPathComponent().appendingPathComponent("saved.dbackup")
        let receipt = try #require(try await live.exportSessionPackage(sessionID: id, to: backup))
        // A small sidecar can finish between yields. Hold the store until reload is waiting.
        let (entered, signal) = AsyncStream<Void>.makeStream(), release = DispatchSemaphore(value: 0)
        let blocker = Task.detached { await owner.holdChatReadFixture(entered: signal, release: release) }
        defer { release.signal() }
        for await _ in entered { break }
        let automatic = Task { try? await live.flush() }
        for _ in 0..<200 where live.writingRevision == nil { try await Task.sleep(for: .milliseconds(2)) }
        try #require(live.writingRevision != nil)
        let reload = Task { try await live.reloadExportedSession(receipt) }
        for _ in 0..<200 where !live.isBusy { try await Task.sleep(for: .milliseconds(2)) }
        try #require(live.isBusy && live.writingRevision != nil)
        release.signal()
        await blocker.value
        try await reload.value
        await automatic.value
        #expect(!live.hasUnwrittenChanges && live.saveIssue == nil)
        try await live.prepareForTermination()
        #expect(await runtime.requests.count == 1)
        try await owner.close()
    }

    @Test func oversizedEditsLeaveAnEmptyDraftSessionRecoverable() async throws {
        let (store, engine, seed) = try await fixture()
        let id = try seed.newSession()
        try configure(seed, session: id)
        try await seed.sendAfterDraft("question", sessionID: id)
        try await seed.flush()
        var filled = try await store.chatState()
        let attempt = try #require(filled.sessions[0].attempts.first)
        let text = String(repeating: "x", count: 32_768)
        let preset = ChatPromptPreset(name: "Long", prompt: text)
        filled.presets.append(preset)
        filled.sessions.append(ChatSession(title: "History"))
        try fillChatStorageForTest(&filled, after: filled.revision, paddingSession: 1, leaving: 8192)
        _ = try await store.saveChatState(filled, expectedRevision: filled.revision)
        let chat = ChatController(store: store) { throw WorkflowIssue("Unexpected dispatch") }
        await chat.load()
        let before = chat.state
        try #require(chat.selectedSession?.draft == "")
        func rejectsSize(_ edit: () throws -> Void) throws {
            do { try edit(); Issue.record("Accepted an edit that cannot be saved") }
            catch let issue as WorkflowIssue { #expect(issue.code == "project.failure.chatRecordSizeLimit") }
        }
        try rejectsSize { try chat.writeSummary(text: text, sessionID: id) }
        try #require(chat.state == before)
        try rejectsSize { try chat.editSystemPrompt(text, sessionID: id) }
        #expect(chat.rejectedPrompts[id] == text && chat.hasInvalidParameterText(sessionID: id))
        try chat.editSystemPrompt("", sessionID: id)
        #expect(chat.rejectedPrompts[id] == nil && !chat.hasInvalidParameterText(sessionID: id))
        try rejectsSize { try chat.applyPreset(preset.id, sessionID: id) }
        try rejectsSize { _ = try chat.editUserMessage(attempt.userMessageID, text: text, sessionID: id) }
        try rejectsSize { _ = try chat.adoptAnswer(attempt.assistantMessageID, text: text, sessionID: id) }
        #expect(chat.state == before && !chat.hasUnwrittenChanges && chat.saveIssue == nil)
        try await chat.flush()
        #expect(try await store.chatState() == before)

        try chat.setSystemPrompt("a", sessionID: id)
        try chat.setSystemPrompt("ok", sessionID: id)
        try rejectsSize { try chat.setSystemPrompt(String(repeating: "\n", count: 5000), sessionID: id) }
        try chat.updateDraft(String(repeating: "y", count: 6000), sessionID: id)
        try rejectsSize { try chat.setSystemPrompt(String(repeating: "z", count: 4000), sessionID: id) }
        try chat.updateDraft("", sessionID: id)
        let sibling = try chat.editUserMessage(attempt.userMessageID, text: "short", sessionID: id)
        let revision = try chat.adoptAnswer(attempt.assistantMessageID, text: "confirmed", sessionID: id)
        try await chat.prepareForTermination()
        let saved = try await store.chatState()
        #expect(saved.sessions[0].systemPrompt == "ok")
        #expect(saved.sessions[0].selectedLeafID == sibling)
        #expect(saved.sessions[0].contextChoices?.adoptedRevisionIDs == [revision])
        #expect(await engine.requests.count == 1)
        try await store.close()
    }

    @Test func admissionRejectsOversizedFrozenRequestWithoutLosingDraft() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(initialDraft: "Please keep this draft")
        try configure(chat, session: id)
        try await chat.flush()
        var filled = chat.state
        filled.sessions.append(ChatSession(title: "History"))
        try fillChatStorageForTest(&filled, after: filled.revision, paddingSession: 1)
        _ = try await store.saveChatState(filled, expectedRevision: chat.state.revision)
        let reopened = ChatController(store: store) { throw WorkflowIssue("Unexpected dispatch") }
        await reopened.load()
        do {
            try await reopened.send(sessionID: id)
            Issue.record("Admitted an unsavable request")
        } catch let issue as WorkflowIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        #expect(reopened.selectedSession?.draft == "Please keep this draft")
        #expect(reopened.selectedSession?.attempts.isEmpty == true && !reopened.hasUnwrittenChanges)
        #expect(await engine.requests.isEmpty)
        try await reopened.prepareForTermination()
        try await store.close()
    }

    // Keep the R5 regression at the former session boundary. Only the byte cap blocks admission.
    @Test func r5SimultaneousSessionAndByteLimitsKeepRecoverableDraft() async throws {
        let (store, _, seed) = try await fixture()
        let id = try seed.newSession(initialDraft: "记")
        try configure(seed, session: id)
        try await seed.flush()
        var filled = seed.state
        filled.sessions += (1..<512).map { _ in ChatSession(title: "History") }
        var deleted = ChatContextChoices()
        deleted.deletedAt = Date()
        filled.sessions[511].contextChoices = deleted
        let revision = seed.state.revision
        try fillChatStorageForTest(&filled, after: revision, paddingSession: 1)
        #expect(try ProjectStore.chatWrite(filled, after: revision).byteCount == filled.storageLimitBytes)
        let saved = try await store.saveChatState(filled, expectedRevision: revision)
        let chat = ChatController(store: store) {
            Issue.record("Dispatched despite full chat state")
            throw WorkflowIssue("Unexpected dispatch")
        }
        await chat.load()
        let before = chat.state
        do {
            try chat.newSession()
            Issue.record("Created a session despite the byte limit")
        } catch let issue as WorkflowIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        do {
            try chat.forkSession(id)
            Issue.record("Forked despite the byte limit")
        } catch let issue as WorkflowIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        do {
            try await chat.send(sessionID: id)
            Issue.record("Admitted an unsavable request")
        } catch let issue as WorkflowIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        #expect(chat.state == before && !chat.hasUnwrittenChanges)
        #expect(chat.selectedSession?.draft == "记" && chat.selectedSession?.attempts.isEmpty == true)
        try chat.updateDraft("记x", sessionID: id)
        await #expect(throws: WorkflowIssue.self) { try await chat.flush() }
        #expect(chat.saveIssueCode == "project.failure.chatRecordSizeLimit")
        #expect(chat.selectedSession?.draft == "记x" && chat.hasUnwrittenChanges)
        let disk = try await store.chatState()
        #expect(disk.revision == saved && disk.sessions.first?.draft == "记")
        try chat.updateDraft("r", sessionID: id)
        try await chat.prepareForTermination()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let recovered = try await reopened.chatState()
        #expect(recovered.selectedSessionID == id && recovered.sessions.count == 512)
        #expect(recovered.sessions.first?.draft == "r" && recovered.sessions.last?.contextChoices?.deletedAt != nil)
        try await reopened.close()
    }

    @Test(arguments: [false, true])
    func ordinary512SessionExportDoesNotOfferRemovalOrBlockGrowth(_ explicitLimit: Bool) async throws {
        let (store, _, _) = try await fixture()
        var state = ChatState()
        #expect(state.storageLimitBytes == nil)
        if explicitLimit { state.storageLimitBytes = 2 * 1024 * 1024 }
        state.sessions = (0..<512).map { ChatSession(title: "Session \($0)") }
        let id = state.sessions[0].id
        state.selectedSessionID = id
        try await store.saveChatState(state, expectedRevision: 0)
        let chat = ChatController(store: store) { throw WorkflowIssue("Unexpected dispatch") }
        await chat.load()
        let original = chat.state
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("ordinary.dbackup")
        let receipt = try await chat.exportSessionPackage(sessionID: id, to: backup)
        #expect(receipt == nil)
        _ = try await ProjectBackup.verify(at: backup)
        #expect(chat.state == original && !chat.hasUnwrittenChanges)
        #expect(try await store.chatState() == original)
        let draft = String(repeating: "x", count: 1_048_576) + "界"
        let created = try chat.newSession(initialDraft: draft)
        try chat.updateDraft(draft + "!", sessionID: created)
        let fork = try chat.forkSession(id)
        try await chat.flush()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let saved = try await reopened.chatState()
        #expect(saved.storageLimitBytes == state.storageLimitBytes && saved.selectedSessionID == fork)
        #expect(saved.sessions.map(\.id) == original.sessions.map(\.id) + [created, fork])
        #expect(saved.sessions.first { $0.id == created }?.draft == draft + "!")
        #expect(saved.sessions.last?.originSessionID == id)
        try await reopened.close()
    }

    @Test func deletedSessionsStillCountTowardLimit() async throws {
        let (store, _, _) = try await fixture()
        let attachment = try await historyAttachment(in: store)
        var state = ChatState()
        state.sessions = (0..<511).map { _ in ChatSession(title: "Saved") }
        var deleted = ChatContextChoices()
        deleted.deletedAt = Date()
        state.sessions[0].contextChoices = deleted
        let message = ChatMessage(parentID: nil, role: .user, text: "Keep these notes", attachments: [attachment])
        state.sessions[1].messages = [message]
        state.sessions[1].selectedLeafID = message.id
        try await store.saveChatState(state, expectedRevision: 0)
        let seed = ChatController(store: store) { throw WorkflowIssue("Unexpected dispatch") }
        await seed.load()
        // Equal-length edits keep both the stale and the tampered receipts at the byte ceiling.
        let changed = "changed after verification"
        let last = try seed.newSession(initialDraft: String(repeating: "x", count: changed.utf8.count))
        _ = try await seed.addAttachment(attachment.reference, name: attachment.name, sessionID: last)
        try await seed.flush()
        var full = seed.state
        try fillChatStorageForTest(&full, after: seed.state.revision, paddingSession: 2)
        try await store.saveChatState(full, expectedRevision: seed.state.revision)
        let chat = ChatController(store: store) { throw WorkflowIssue("Unexpected dispatch") }
        await chat.load()
        #expect(throws: WorkflowIssue.self) { try chat.newSession() }
        #expect(throws: WorkflowIssue.self) { try chat.forkSession(last) }
        #expect(chat.state.selectedSessionID == last && chat.state.sessions.count == 512)
        #expect(try await store.chatState().sessions[0].contextChoices?.deletedAt != nil)
        let root = store.rootURL.deletingLastPathComponent()
        let archive = root.appendingPathComponent("one.dbackup")
        let original = try #require(try await chat.exportSessionPackage(sessionID: last, to: root.appendingPathComponent("old.dbackup")))
        try chat.updateDraft(changed, sessionID: last)
        try await chat.flush()
        #expect(try ProjectStore.chatWrite(chat.state, after: chat.state.revision).byteCount == full.storageLimitBytes)
        await #expect(throws: WorkflowIssue.self) { try await chat.retireArchivedSession(original) }
        // A matching revision alone is insufficient if the archive changed after export.
        let damaged = root.appendingPathComponent("damaged.dbackup")
        let stale = try #require(try await chat.exportSessionPackage(sessionID: last, to: damaged))
        let bytes = Data(try #require(attachment.textSnapshot).utf8)
        let files = try FileManager.default.subpathsOfDirectory(atPath: damaged.path)
        let copied = try #require(files.first { file in
            let url = damaged.appendingPathComponent(file)
            return (try? Data(contentsOf: url)) == bytes
        })
        var replacement = bytes
        replacement[0] ^= 1
        try replacement.write(to: damaged.appendingPathComponent(copied), options: .atomic)
        await #expect(throws: (any Error).self) { try await chat.retireArchivedSession(stale) }
        #expect(chat.state.sessions.count == 512 && chat.selectedSession?.id == last)
        #expect(try await store.chatState().sessions == chat.state.sessions)
        #expect(try await store.workflowText(attachment.reference) == attachment.textSnapshot)
        let ticket = try #require(try await chat.exportSessionPackage(sessionID: last, to: archive))
        #expect(try await store.chatState().sessions.count == 512)
        try await chat.retireArchivedSession(ticket)
        await #expect(throws: WorkflowIssue.self) { try await chat.retireArchivedSession(ticket) }
        #expect(try await store.chatState().sessions.count == 511)
        let created = try chat.newSession()
        // The empty replacement costs fewer bytes than the archived draft and attachment.
        var refilled = chat.state
        let index = try #require(refilled.sessions.firstIndex { $0.id == created })
        try fillChatStorageForTest(&refilled, after: chat.state.revision, paddingSession: index)
        try chat.updateDraft(refilled.sessions[index].draft, sessionID: created)
        try await chat.flush()
        #expect(throws: WorkflowIssue.self) { try chat.forkSession(state.sessions[1].id) }
        // Explicitly archive the padding session to free enough space for the fork.
        let spareID = state.sessions[2].id
        let spare = try #require(try await chat.exportSessionPackage(sessionID: spareID,
            to: root.appendingPathComponent("spare.dbackup")))
        try await chat.retireArchivedSession(spare)
        let origin = state.sessions[1].id
        let fork = try chat.forkSession(origin)
        try await chat.flush()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let saved = try await reopened.chatState()
        #expect(saved.sessions.count == 512 && saved.selectedSessionID == fork)
        #expect(saved.storageLimitBytes == full.storageLimitBytes)
        #expect(saved.sessions.first { $0.id == created }?.draft == refilled.sessions[index].draft)
        let retained = state.sessions.map(\.id).filter { $0 != spareID }
        #expect(Set(saved.sessions.map(\.id)) == Set(retained + [created, fork]))
        #expect(saved.sessions.first { $0.id == state.sessions[0].id }?.contextChoices?.deletedAt != nil)
        #expect(saved.sessions.first { $0.id == origin }?.messages == [message])
        let branch = try #require(saved.sessions.first { $0.id == fork })
        #expect(branch.originSessionID == origin && branch.originLeafID == message.id)
        #expect(branch.messages == [message])
        #expect(try await reopened.workflowText(attachment.reference) == attachment.textSnapshot)
        let reopenedChat = ChatController(store: reopened) { throw WorkflowIssue("Unexpected dispatch") }
        await reopenedChat.load()
        #expect(throws: WorkflowIssue.self) { try reopenedChat.setDeleted(false, sessionID: last) }
        let softDeleted = state.sessions[0].id
        try reopenedChat.setDeleted(false, sessionID: softDeleted)
        try await reopenedChat.flush()
        try await reopened.close()
        let again = try await ProjectStore.open(at: store.rootURL)
        let recovered = try await again.chatState()
        let back = try #require(recovered.sessions.first { $0.id == softDeleted })
        #expect(back.contextChoices?.deletedAt == nil && recovered.sessions.count == 512)
        #expect(!recovered.sessions.contains { $0.id == last })
        try await again.close()
        let restored = root.appendingPathComponent("one.dproject")
        _ = try await ProjectStore.restoreBackup(at: archive, to: restored)
        let independent = try await ProjectStore.open(at: restored)
        let independentState = try await independent.chatState()
        #expect(independentState.storageLimitBytes == full.storageLimitBytes)
        let archived = independentState.sessions
        #expect(archived.map(\.id) == [last])
        #expect(archived.first?.draft == "changed after verification")
        #expect(archived.first?.attachments.map(\.reference) == [attachment.reference])
        #expect(try await independent.workflowText(attachment.reference) == attachment.textSnapshot)
        try await independent.close()
    }

    @Test func sidecarPublicationFailureRetriesOnlyItsOwnBytes() async throws {
        let (store, engine, chat) = try await fixture()
        _ = try chat.newSession(); try await chat.flush()
        let before = try await store.chatState()
        var candidate = before
        candidate.sessions[0].title = "durable candidate"
        await #expect(throws: (any Error).self) {
            _ = try await store.saveChatState(candidate, expectedRevision: before.revision,
                                              afterPublication: { throw WorkflowIssue("controlled post-publication failure") })
        }
        let revision = try await store.saveChatState(candidate, expectedRevision: before.revision)
        #expect(revision == before.revision + 1)
        var changed = candidate
        changed.sessions[0].title = "another candidate"
        await #expect(throws: (any Error).self) {
            _ = try await store.saveChatState(changed, expectedRevision: revision,
                afterPublication: { throw WorkflowIssue("controlled second failure") })
        }
        // A different in-memory value must be saved, not acknowledged as identical.
        let next = try await store.saveChatState(candidate, expectedRevision: revision)
        #expect(next == revision + 2)
        #expect((try await store.chatState()).sessions[0].title == "durable candidate")
        #expect(await engine.requests.isEmpty)
        try await store.close()
    }
}

@MainActor private extension ChatController {
    func sendAfterDraft(_ text: String, sessionID: UUID) async throws {
        try updateDraft(text, sessionID: sessionID)
        try await send(sessionID: sessionID); await waitForCompletion()
    }
}

private extension ProjectStore {
    func holdChatReadFixture(entered: AsyncStream<Void>.Continuation, release: DispatchSemaphore) {
        entered.yield(()); entered.finish()
        // Test-only actor occupation; bounded even if the test fails before release.
        _ = release.wait(timeout: .now() + 3)
    }
}

extension ChatTests {
    @Test func storageIsOptInAndABlockedDraftCanBeRescuedWithoutAnImplicitSend() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession()
        try configure(chat, session: id)
        try await chat.flush()
        let usage = try await store.chatStorageUsage()
        #expect(usage.limitBytes == nil)
        #expect(usage.largestSessionID == id)
        let limit = usage.usedBytes + 1_000
        try await chat.setStorageLimit(bytes: limit)
        #expect(try await store.chatState().storageLimitBytes == limit)
        let draft = String(repeating: "keep", count: 500)
        try chat.updateDraft(draft, sessionID: id)
        await #expect(throws: WorkflowIssue.self) { try await chat.flush() }
        #expect(chat.storageLimitRequiresDecision)
        #expect(try chat.storageUsage().isAtLimit)
        #expect(chat.selectedSession?.draft == draft)
        #expect(try await store.chatState().sessions.first?.draft == "")
        try await chat.setStorageLimit(bytes: limit + 10_000)
        #expect(!chat.storageLimitRequiresDecision)
        #expect(try await store.chatState().sessions.first?.draft == draft)
        try await chat.setStorageLimit(bytes: nil)
        #expect(await engine.requests.isEmpty)
        let url = store.rootURL
        try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        let saved = try await reopened.chatState()
        #expect(saved.storageLimitBytes == nil)
        #expect(saved.sessions.first?.draft == draft)
        try await reopened.close()
    }

    @Test func publishedPageIsImmutableAndConflictDoesNotRetireTheOriginal() async throws {
        let (store, _, chat) = try await fixture()
        let first = try chat.newSession()
        try configure(chat, session: first)
        try await chat.sendAfterDraft("first", sessionID: first)
        try await chat.flush()
        let index = store.rootURL.appendingPathComponent("quick-chat.json")
        let data = try Data(contentsOf: index)
        let entry = try #require(JSONDecoder().decode(ChatLedger.Index.self, from: data).pages.first?.first)
        let page = store.rootURL.appendingPathComponent(entry.path)
        let original = try Data(contentsOf: page)
        let number = try #require(FileManager.default.attributesOfItem(atPath: page.path)[.systemFileNumber] as? NSNumber)
        let second = try chat.newSession()
        try chat.updateDraft("unrelated", sessionID: second)
        try await chat.flush()
        #expect(try FileManager.default.attributesOfItem(atPath: page.path)[.systemFileNumber] as? NSNumber == number)
        var replacement = try await store.chatState()
        let retained = try Data(contentsOf: index)
        replacement.sessions.removeAll { $0.id == first }
        let edited = replacement
        await #expect(throws: (any Error).self) {
            _ = try await store.saveChatState(edited, expectedRevision: edited.revision) {
                try retained.write(to: index, options: .atomic)
            }
        }
        #expect(try Data(contentsOf: page) == original)
        try await store.close(preserveExternalChanges: true)
        let opened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await opened.chatState().sessions.count == 2)
        try Data(repeating: 32, count: original.count).write(to: page, options: .atomic)
        await #expect(throws: (any Error).self) { _ = try await opened.chatState() }
        try await opened.close(preserveExternalChanges: true)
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

    @Test func interleavedAssetProvenanceRestoresExactBytesAndDoesNotLeakAnUnselectedChat() throws {
        let project = UUID()
        func asset(_ strings: [String]) -> WorkflowAssetRecord {
            let messages = strings.map { TextMessage(role: .user, parts: [.text($0)]) }
            let request = InferenceRequest(model: .init(directory: URL(fileURLWithPath: "/test"), revision: "fixture"),
                input: .text(.init(prompt: "", messages: messages, seed: 42, topK: 20, presencePenalty: 1.5)),
                priority: .interactive, loadingSelection: .automatic)
            let ref = WorkflowAssetReference(projectID: project, assetID: UUID(), kind: .text, sha256: String(repeating: "0", count: 64))
            return .init(reference: ref, operationID: WorkflowModelRoutes.qwen35, request: request)
        }
        let large = String(repeating: "long", count: 30_000)
        let archive = WorkflowArchive(assets: [asset([large]), asset(["private"]), asset([large, "é"]), asset([large, "e\u{301}"])])
        let data = try ProjectStore.workflowBytes(archive)
        #expect(data.count < large.utf8.count * 2)
        var loaded = try JSONDecoder().decode(WorkflowArchive.self, from: data)
        var cycle = loaded
        cycle.messageTable?[0] = .init(parent: 0, message: .init(role: .user, parts: [.text("x")]))
        #expect(throws: ProjectStoreError.self) { try cycle.unpackTextHistory() }
        try loaded.unpackTextHistory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(archive) == encoder.encode(loaded))
        #expect(try ProjectStore.workflowBytes(loaded) == data)
        loaded.assets.remove(at: 1)
        #expect(try ProjectStore.workflowBytes(loaded).range(of: Data("private".utf8)) == nil)
    }
}

extension ChatTests {
    @Test func answerJournalAddsOnlyTheNewTurnAndRestoresWithoutTheSource() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession()
        try configure(chat, session: id)
        let root = store.rootURL
        let folder = root.appendingPathComponent(WorkflowHistory.directory)
        let prompt = String(repeating: "unique ", count: 1500)
        try await chat.sendAfterDraft(prompt, sessionID: id)
        try await chat.flush()
        let first = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let page = try #require(first.first)
        let saved = try Data(contentsOf: page)
        #expect(saved.range(of: Data(prompt.utf8)) != nil)
        try await chat.sendAfterDraft("follow-up", sessionID: id)
        try await chat.flush()
        let pages = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(pages.count == first.count + 1)
        for item in pages where !first.contains(item) {
            #expect(try Data(contentsOf: item).range(of: Data(prompt.utf8)) == nil)
        }
        let expected = await engine.requests
        try #require(expected.count == 2)
        let plan = try await store.backupPlan()
        for name in [WorkflowHistory.directory, ChatLedger.directory] {
            let files = plan.files.filter { !$0.relativePath.hasPrefix(name + "/") }
            try #require(files.count < plan.files.count)
            let omitted = ProjectBackupPlan(projectID: plan.projectID, revision: plan.revision, files: files)
            let bad = root.deletingLastPathComponent().appendingPathComponent(name + "-omitted.dbackup")
            await #expect(throws: (any Error).self) { _ = try await ProjectBackup.create(omitted, at: bad) }
            #expect(!FileManager.default.fileExists(atPath: bad.path))
        }
        let backup = root.deletingLastPathComponent().appendingPathComponent("journal.dbackup")
        let destination = root.deletingLastPathComponent().appendingPathComponent("journal.dproject")
        _ = try await store.createBackup(at: backup)
        try Data("corrupt".utf8).write(to: page, options: .atomic)
        await #expect(throws: (any Error).self) { _ = try await store.workflowState() }
        try await store.close(preserveExternalChanges: true)
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination)
        let actual = try await restored.workflowState().archive?.assets.compactMap(\.request)
        #expect(actual == expected)
        #expect(try await restored.chatState().sessions.first?.attempts.count == 2)
        try await restored.close()
    }
}
