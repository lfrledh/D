import DTestSupport
import DInference
import Foundation
import Darwin
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DWorkbench

actor ChatTemplateCapture {
    private(set) var requests: [TextRequest] = []
    private(set) var releases = 0
    func append(_ request: TextRequest) { requests.append(request) }
    func release() { releases += 1 }
}

actor ChatFixtureEngine: InferenceEngine {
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

actor ChatOutcomeGate {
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

actor ChatGatedEngine: InferenceEngine {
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

actor ChatGatedToolTransport: ChatWebTransport {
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
    @Test func quotePublicationDoesNotAppendAfterProjectExit() async throws {
        let (store, _, old) = try await fixture()
        let id = try old.newSession(); try configure(old, session: id)
        try await old.sendAfterDraft("foo foo", sessionID: id); try await old.flush()
        var accepting = true
        let chat = ChatController(store: store, allowsSubmission: { accepting }) { throw DIssue("No inference") }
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
        try await waitForTestState(.milliseconds(500), onTimeout: { Issue.record($0) }) { started }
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
        try await chat.saveKnowledgeQuote(first, sessionID: id, assetID: firstID)
        try await chat.saveKnowledgeQuote(first, sessionID: id, assetID: firstID)
        #expect(chat.state.knowledgeDocuments?.map(\.id) == [firstID])
        #expect(chat.state.knowledgeDocuments?.first?.material.textSnapshot == "foo")
        await #expect(throws: (any Error).self) {
            try await chat.saveKnowledgeQuote(second, sessionID: id, assetID: firstID)
        }
        #expect(chat.state.knowledgeDocuments?.map(\.id) == [firstID])

        let secondID = publication.id(for: second)
        #expect(secondID != firstID && publication.id(for: second) == secondID)
        try await chat.appendQuote(second, instruction: "Explain", sessionID: id, assetID: secondID)
        let assets = try await store.workflowState().archive?.assets ?? []
        #expect(assets.first { $0.reference.assetID == firstID }?.metadata["utf16Location"] == "0")
        #expect(assets.first { $0.reference.assetID == secondID }?.metadata["utf16Location"] == "4")
        try await chat.flush(); try await store.close()
    }

    @Test func legacyWhitespacePresetRemainsReadableWhileNewWritesRejectIt() async throws {
        let (store, _, chat) = try await fixture()
        var legacy = try await store.chatState()
        legacy.presets = [.init(name: " ", prompt: "old preserved instructions")]
        _ = try await store.saveChatState(legacy, expectedRevision: legacy.revision)
        let reader = ChatController(store: store) { throw DIssue("No inference in migration test") }
        await reader.load()
        #expect(reader.isLoaded && reader.error == nil)
        _ = try reader.newSession()
        try await reader.flush()
        #expect(try await store.chatState().presets == legacy.presets)
        #expect(throws: (any Error).self) { try reader.setPreset(.init(name: " ", prompt: "new")) }
        #expect(chat.state.presets.isEmpty)
        try await store.close()
    }

    @Test func presetExportIsSettingsOnlyAndRefusesChangedDestination() async throws {
        let (store, _, chat) = try await fixture()
        let before = await store.snapshot()
        let preset = ChatPromptPreset(name: "中文 👩🏽‍🎨", prompt: "Keep original e\u{301}")
        let parent = store.rootURL.deletingLastPathComponent(), exportID = UUID()
        let receipt = try await store.exportChatPresets([preset], exportID: exportID, directory: parent)
        let file = parent.appendingPathComponent("chat-presets-" + exportID.uuidString + ".dexport/presets.json")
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

    @Test func newConversationDefaultsUseOnlyInjectedSuiteAndDoNotRewriteExistingSessions() async throws {
        let (store, _, oldChat) = try await fixture()
        let suite = "D.Chat.Defaults." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let chat = ChatController(store: store, settings: settings) { throw DIssue("No model calls in defaults test") }
        await chat.load()
        let (otherStore, _, _) = try await fixture()
        let other = ChatController(store: otherStore, settings: settings) { throw DIssue("No model calls in defaults test") }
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

    func fixture(ownsPersonalMemory: Bool = false, personalMemoryProvider: @escaping @MainActor () -> ChatController? = { nil }, memoryCount: Int = 0, freeBytes: Int? = nil,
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
        let chat = ChatController(store: store) { throw DIssue("unexpected") }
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
        let copy = ChatController(store: store) { throw DIssue("unexpected") }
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
        #expect(throws: DIssue.self) { try copy.quoteSource(kind: .message, id: source.assistantMessageID, sessionID: fork) }
        #expect(throws: DIssue.self) { try copy.adoptAnswer(source.assistantMessageID, text: "manual", sessionID: fork) }
        #expect(throws: DIssue.self) { try copy.contextPreview(sessionID: fork) }
        #expect(await engine.requests.count == 1)
        try await store.close()
    }

    func configure(_ controller: ChatController, session: UUID) throws {
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        node.parameters["maximumPromptTokens"] = .integer(8192)
        // Match the controlled engine used by this fixture, independently of catalog defaults.
        node.parameters["maximumOutputTokens"] = .integer(256)
        try controller.updateConfiguration(node, sessionID: session)
    }
    func imageData() throws -> Data {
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
        await #expect(throws: DIssue.self) { try await chat.prepareForTermination() }
        try FileManager.default.removeItem(at: obstruction)
        await chat.retrySave()
        #expect(chat.pendingSaveAttemptID == nil && chat.saveIssue == nil)
        #expect(await engine.requests.count == 1)
        try await chat.flush(); try await store.close()
    }

    func historyAttachment(in store: ProjectStore) async throws -> ChatAttachment {
        let text = "Original notes · 原稿"
        let reference = try await store.publishWorkflowAsset(data: Data(text.utf8), mediaType: "text/plain",
            name: "notes.txt", operationID: "d.asset.import").record.reference
        return ChatAttachment(name: "notes.txt", reference: reference, textSnapshot: text)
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
            #expect(throws: DIssue.self) { try chat.applyPreset(preset.id, sessionID: id) }
            #expect(chat.state == before)
            #expect(await engine.requests.isEmpty)
        }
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
        let chat = ChatController(store: store) { throw DIssue("Unexpected dispatch") }
        await chat.load()
        let (entered, signal) = AsyncStream<Void>.makeStream(), release = DispatchSemaphore(value: 0)
        let blocker = Task.detached { await store.holdChatReadFixture(entered: signal, release: release) }
        defer { release.signal() }
        for await _ in entered { break }
        try chat.updateDraft("a", sessionID: id)
        let writing = Task { try await chat.flush() }
        try await waitForTestState(.milliseconds(400), poll: .milliseconds(2), onTimeout: { Issue.record($0) }) { chat.writingRevision != nil }
        try #require(chat.writingRevision == 9)
        #expect(throws: DIssue.self) { try chat.setSystemPrompt("x", sessionID: id) }
        #expect(chat.selectedSession?.systemPrompt == "")
        release.signal()
        await blocker.value
        try await writing.value
        var last = try await store.chatState()
        #expect(last.revision == 9)
        // Revision 10 uses the final available byte. Retry of a published write must not append revision 11.
        last.sessions[0].draft = "b"
        let exact = last
        await #expect(throws: DIssue.self) {
            _ = try await store.saveChatState(exact, expectedRevision: 9, afterPublication: { throw DIssue("sync") })
        }
        #expect(try await store.saveChatState(exact, expectedRevision: 9) == 10)
        try await store.close()
    }

    // R5.1 A01–03/A06. Read the file independently of the live controller and store cache.
    func r51DiskChat(_ file: URL) throws -> ChatState {
        let fd = try ProjectFiles.openDirectory(file.deletingLastPathComponent())
        defer { Darwin.close(fd) }
        return try ChatLedger.decode(Data(contentsOf: file), in: fd).state
    }

    func r51CheckCopy(_ backup: URL, sessionID: UUID, draft: String,
                              verify: (ProjectStore, ChatSession) async throws -> Void) async throws {
        let destination = backup.deletingPathExtension().appendingPathExtension("dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let copy = try await ProjectStore.open(at: destination)
        let editor = ChatController(store: copy) { throw DIssue("Unexpected recovery inference") }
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

    enum R51Conflict: CaseIterable, Sendable {
        case singleSession, stayOnA, selectB, editB, savedSelectionB
    }

    func exercisePendingRecovery(_ scenario: R51Conflict, owner: ProjectSession?,
                                         projectEngine: ChatFixtureEngine? = nil) async throws {
        let interrupt: @Sendable (URL, WorkflowStoreCheckpoint) throws -> Void = { url, checkpoint in
            guard case .manifestPublished = checkpoint else { return }
            var external = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: url))
            external.name = "R51 concurrent writer"
            try ProjectFiles.manifestData(external).write(to: url, options: .atomic)
            throw DIssue("R51 interrupted after answer publication")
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
        await chat.waitForAdmittedWrites()
        let initial = try r51DiskChat(sidecar)
        try #require(initial.selectedSessionID == aID)
        if scenario == .savedSelectionB {
            // The answering service is still held by the gate. Let a real
            // selection autosave win first and verify exactly what it changed.
            let second = try #require(bID)
            try chat.selectSession(second)
            try chat.updateDraft(editedB, sessionID: second)
            let until = ContinuousClock.now + .seconds(5)
            while chat.hasUnwrittenChanges && ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(!chat.hasUnwrittenChanges)
        }
        let baseline = try Data(contentsOf: sidecar)
        let disk = try r51DiskChat(sidecar)
        if scenario == .savedSelectionB {
            var expected = initial
            expected.selectedSessionID = bID
            let selectedIndex = try #require(expected.sessions.firstIndex { $0.id == bID })
            expected.sessions[selectedIndex].draft = editedB
            expected.revision += 1
            try #require(disk == expected)
        } else {
            try #require(disk == initial)
        }
        let running = try #require(disk.sessions.first { $0.id == aID }?.attempts.first)
        try #require(running.output == nil && running.status != .completed)
        let before = try JSONDecoder().decode(ProjectManifest.self, from: Data(contentsOf: url))
        if let bID {
            let persisted = scenario == .savedSelectionB ? editedB : savedB
            try #require(disk.sessions.first(where: { $0.id == bID })?.draft == persisted)
            if scenario == .selectB || scenario == .editB { try chat.selectSession(bID) }
            if scenario == .editB { try chat.updateDraft(editedB, sessionID: bID) }
        }
        let selected: UUID? = (scenario == .selectB || scenario == .editB || scenario == .savedSelectionB) ? bID : aID
        try #require(chat.activeSessionID == aID && chat.state.selectedSessionID == selected)
        try #require(try Data(contentsOf: sidecar) == baseline)
        // Deliberately exercise the other ordering as well. Pause only the
        // deferred timer between the in-memory edit and the conflicting
        // publication. Explicit completion writes still run and must fail.
        do {
            let unsaved = scenario == .selectB || scenario == .editB
            if unsaved { chat.pauseProjectSwitchAutosave() }
            defer { if unsaved { chat.resumeProjectSwitchAutosave() } }
            await gate.release()
            await chat.waitForCompletion()
        }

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
                let keepsEdit = scenario == .editB || scenario == .savedSelectionB
                try #require(draft == (keepsEdit ? editedB : savedB))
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
            await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([a]) }
            try checkRetained()
            let second = try #require(bID)
            let b = try #require(try await chat.exportSessionPackage(sessionID: second, to: bURL, following: a))
            #expect(b.needsReload && !b.independentFiles)
            try checkRetained()
            try await chat.reloadExportedSessions([a, b])
        } else {
            try await chat.reloadExportedSessions([a])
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

    enum ManifestScenario: CaseIterable, Sendable { case normal, interrupted, externallyEdited }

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
        let chat = ChatController(store: store) { throw DIssue("Unexpected dispatch") }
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
        let seed = ChatController(store: store) { throw DIssue("Unexpected dispatch") }
        await seed.load()
        // Equal-length edits keep both the stale and the tampered receipts at the byte ceiling.
        let changed = "changed after verification"
        let last = try seed.newSession(initialDraft: String(repeating: "x", count: changed.utf8.count))
        _ = try await seed.addAttachment(attachment.reference, name: attachment.name, sessionID: last)
        try await seed.flush()
        var full = seed.state
        try fillChatStorageForTest(&full, after: seed.state.revision, paddingSession: 2)
        try await store.saveChatState(full, expectedRevision: seed.state.revision)
        let chat = ChatController(store: store) { throw DIssue("Unexpected dispatch") }
        await chat.load()
        #expect(throws: DIssue.self) { try chat.newSession() }
        #expect(throws: DIssue.self) { try chat.forkSession(last) }
        #expect(chat.state.selectedSessionID == last && chat.state.sessions.count == 512)
        #expect(try await store.chatState().sessions[0].contextChoices?.deletedAt != nil)
        let root = store.rootURL.deletingLastPathComponent()
        let archive = root.appendingPathComponent("one.dbackup")
        let original = try #require(try await chat.exportSessionPackage(sessionID: last, to: root.appendingPathComponent("old.dbackup")))
        try chat.updateDraft(changed, sessionID: last)
        try await chat.flush()
        #expect(try ProjectStore.chatWrite(chat.state, after: chat.state.revision).byteCount == full.storageLimitBytes)
        await #expect(throws: DIssue.self) { try await chat.retireArchivedSession(original) }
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
        await #expect(throws: DIssue.self) { try await chat.retireArchivedSession(ticket) }
        #expect(try await store.chatState().sessions.count == 511)
        let created = try chat.newSession()
        // The empty replacement costs fewer bytes than the archived draft and attachment.
        var refilled = chat.state
        let index = try #require(refilled.sessions.firstIndex { $0.id == created })
        try fillChatStorageForTest(&refilled, after: chat.state.revision, paddingSession: index)
        try chat.updateDraft(refilled.sessions[index].draft, sessionID: created)
        try await chat.flush()
        #expect(throws: DIssue.self) { try chat.forkSession(state.sessions[1].id) }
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
        let reopenedChat = ChatController(store: reopened) { throw DIssue("Unexpected dispatch") }
        await reopenedChat.load()
        #expect(throws: DIssue.self) { try reopenedChat.setDeleted(false, sessionID: last) }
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
                                              afterPublication: { throw DIssue("controlled post-publication failure") })
        }
        let revision = try await store.saveChatState(candidate, expectedRevision: before.revision)
        #expect(revision == before.revision + 1)
        var changed = candidate
        changed.sessions[0].title = "another candidate"
        await #expect(throws: (any Error).self) {
            _ = try await store.saveChatState(changed, expectedRevision: revision,
                afterPublication: { throw DIssue("controlled second failure") })
        }
        // A different in-memory value must be saved, not acknowledged as identical.
        let next = try await store.saveChatState(candidate, expectedRevision: revision)
        #expect(next == revision + 2)
        #expect((try await store.chatState()).sessions[0].title == "durable candidate")
        #expect(await engine.requests.isEmpty)
        try await store.close()
    }
}

@MainActor extension ChatController {
    func sendAfterDraft(_ text: String, sessionID: UUID) async throws {
        try updateDraft(text, sessionID: sessionID)
        try await send(sessionID: sessionID); await waitForCompletion()
    }
}

extension ProjectStore {
    func holdChatReadFixture(entered: AsyncStream<Void>.Continuation, release: DispatchSemaphore) {
        entered.yield(()); entered.finish()
        // Test-only actor occupation; bounded even if the test fails before release.
        _ = release.wait(timeout: .now() + 3)
    }
}
