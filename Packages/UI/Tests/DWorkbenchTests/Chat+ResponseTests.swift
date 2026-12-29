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
    @Test func capturedTextSelectionPreservesProvenanceAndRefusesReentrantRebind() async throws {
        let suite = "chat-freeze-" + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let b = WorkflowModelBookmarks(settings: settings)
        let a = ModelID(), other = ModelID(), identity = "text:fixture"
        let unique = try await b.source(identity: identity, kind: .text) { [a] }
        #expect(unique == .unique(a))
        await #expect(throws: DIssue.self) {
            try await b.source(identity: identity, kind: .text) { [a, other] }
        }
        await #expect(throws: DIssue.self) {
            try await b.source(identity: identity, kind: .text) { [] }
        }
        await #expect(throws: DIssue.self) {
            try await b.source(identity: identity, kind: .text) {
                try b.rememberInstallation(identity: identity, id: other)
                return [a]
            }
        }
        #expect(try b.selectedSource(identity: identity, kind: .text) == .selected(other))
        try b.remember(identity: identity, kind: .text, name: "legacy", bookmark: Data([1]))
        let legacy = try await b.source(identity: identity, kind: .text) { [other] }
        guard case .directory(let saved) = legacy else { Issue.record("Ignored older directory"); return }
        #expect(saved.bookmark == Data([1]))
        try b.remember(identity: identity, kind: .text, name: "legacy", bookmark: Data([2]))
        #expect(try b.selectedSource(identity: identity, kind: .text) != legacy)
        try b.rememberInstallation(identity: identity, id: a)
        let captured = try await b.source(identity: identity, kind: .text) { [other] }
        #expect(captured == .selected(a))
        settings.set(["broken": "not a UUID"], forKey: "workbench.workflowImageInstallations.v1")
        await #expect(throws: DIssue.self) {
            try await b.source(identity: identity, kind: .text) { [other] }
        }
    }

    @Test func editingWhileResolvingInstallationCancelsBeforePreparingSearchOrSend() async throws {
        let (store, engine, chat) = try await fixture()
        let sid = try chat.newSession()
        try configure(chat, session: sid)
        try chat.updateDraft("send this", sessionID: sid)
        var entered = false
        let (resume, signal) = AsyncStream<Void>.makeStream()
        chat.captureModel = { _ in
            entered = true
            for await _ in resume { break }
            return { _, _ in throw CancellationError() }
        }
        let sending = Task { try await chat.send(sessionID: sid) }
        defer { signal.finish() }
        try await waitForTestState(.seconds(2), onTimeout: { Issue.record($0) }) { entered }
        try #require(entered)
        try chat.updateDraft("not submitted", sessionID: sid)
        signal.yield(()); signal.finish()
        await #expect(throws: (any Error).self) { try await sending.value }
        await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.isEmpty == true)
        #expect(chat.selectedSession?.messages.isEmpty == true)
        #expect(chat.selectedSession?.draft == "not submitted")
        #expect(chat.selectedSession?.toolActivities?.isEmpty != false)
        #expect(await engine.requests.isEmpty)
        try await chat.prepareForTermination()
        try await store.close()
    }

    @Test func ordinarySendPinsInstallationBeforeChatFlush() async throws {
        let (store, engine, _) = try await fixture()
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        let a = ModelID(), b = ModelID()
        var selected = a
        var released: [ModelID] = []
        func binding(_ id: ModelID, _ identity: String) -> WorkflowModelBinding {
            .init(identity: identity,
                  reference: .init(directory: store.rootURL, revision: identity, installationID: id.rawValue),
                  backendID: "fixture.text", installationID: id,
                  operationID: WorkflowModelRoutes.qwen35,
                  textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                        profile: TextExecutionCapability.qwen35VLMProfile),
                  release: { released.append(id) })
        }
        let chat = ChatController(store: store) {
            let service = WorkflowServices(store: store, session: runtime,
                installationBookmark: { _ in selected }) { _, identity in
                    binding(selected, identity)
                }
            return service
        }
        chat.captureModel = { identity in
            let id = selected
            return { _, requested in
                try #require(identity == requested)
                return binding(id, identity)
            }
        }
        await chat.load()
        let sid = try chat.newSession()
        try configure(chat, session: sid)
        try chat.updateDraft("first", sessionID: sid)
        try await chat.flush()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let blocker = Task.detached { await store.holdChatReadFixture(entered: signal, release: release) }
        defer { release.signal() }
        for await _ in entered { break }
        try await chat.send(sessionID: sid)
        try await waitForTestState(.seconds(1), onTimeout: { Issue.record($0) }) { chat.writingRevision != nil }
        try #require(chat.isRunning && chat.writingRevision != nil)
        #expect(await engine.requests.isEmpty)
        selected = b
        release.signal()
        await blocker.value
        await chat.waitForCompletion()
        try #require(chat.selectedSession?.attempts.last?.status == .completed)
        #expect(await engine.requests.first?.model.installationID == a.rawValue)
        try await chat.sendAfterDraft("next", sessionID: sid)
        let ids = await engine.requests.map(\.model.installationID)
        #expect(ids == [a.rawValue, b.rawValue])
        #expect(released == [a, b])
        // The engine omits execution receipts but the published asset still has its request.
        let original = try #require(chat.selectedSession?.attempts.first)
        try #require(original.executionRecords?.isEmpty != false)
        let ref = try #require(original.output)
        let asset = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref).record
        try #require(asset?.request?.model.installationID == a.rawValue)
        try chat.updateDraft("keep", sessionID: sid)
        var target = original.id
        for _ in 0..<2 {
            try await chat.reproduce(target, sessionID: sid)
            await chat.waitForCompletion()
            let bad = try #require(chat.selectedSession?.attempts.last)
            #expect(bad.status == .failed && bad.issueCode == "workflow.issue.modelIdentityMismatch")
            #expect(await engine.requests.count == 2)
            target = bad.id
        }
        selected = a
        try await chat.reproduce(target, sessionID: sid)
        await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.status == .completed)
        #expect(chat.selectedSession?.draft == "keep")
        #expect(await engine.requests.map(\.model.installationID) == [a.rawValue, b.rawValue, a.rawValue])
        #expect(released == [a, b, b, b, a])
        // The fork keeps its selected answer but not the original sibling. Its own asset
        // pins A even without the optional execution receipt.
        let replay = try #require(chat.selectedSession?.attempts.last)
        let fork = try chat.forkSession(sid, leafID: replay.assistantMessageID)
        try #require(chat.selectedSession?.attempts.map(\.id) == [replay.id])
        selected = b
        try await chat.reproduce(replay.id, sessionID: fork)
        await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.issueCode == "workflow.issue.modelIdentityMismatch")
        #expect(await engine.requests.count == 3)
        selected = a
        try await chat.reproduce(replay.id, sessionID: fork)
        await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.status == .completed)
        #expect(await engine.requests.map(\.model.installationID) == [a.rawValue, b.rawValue, a.rawValue, a.rawValue])
        #expect(released == [a, b, b, b, a, b, a])
        try await chat.prepareForTermination()
        try await store.close()
    }

    @Test func exactReplayRejectsReplacementAndRetryOfRejectedReplay() async throws {
        let (store, engine, writer) = try await fixture()
        let id = try writer.newSession()
        try configure(writer, session: id)
        try await writer.sendAfterDraft("original", sessionID: id)
        try writer.updateDraft("keep me", sessionID: id)
        try await writer.prepareForTermination()
        let request = try #require(await engine.requests.first)
        let a = ModelID(), b = ModelID()
        func ref(_ id: ModelID) -> ModelReference {
            .init(directory: request.model.directory, revision: request.model.revision, installationID: id.rawValue)
        }
        var state = try await store.chatState()
        var receipt = InferenceExecutionRecord(
            request: .init(id: request.id, model: ref(a), input: request.input),
            backend: .init(id: "fixture.text", version: "1", capabilities: [.textGeneration]), budget: 128)
        receipt.executionStarted = true
        receipt.state = .completed
        state.sessions[0].attempts[0].executionRecords = [receipt]
        try await store.saveChatState(state, expectedRevision: state.revision)
        let original = state.sessions[0].attempts[0]
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        var selected = b
        var releases = 0
        let chat = ChatController(store: store) {
            WorkflowServices(store: store, session: runtime) { _, identity in
                .init(identity: identity, reference: ref(selected), backendID: "fixture.text",
                      installationID: selected, operationID: original.node.operationID,
                      textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                            profile: TextExecutionCapability.qwen35VLMProfile),
                      release: { releases += 1 })
            }
        }
        await chat.load()
        var target = original.id
        for count in 1...2 {
            try await chat.reproduce(target, sessionID: id)
            await chat.waitForCompletion()
            let result = try #require(chat.selectedSession?.attempts.last)
            #expect(result.replayedAttemptID == target)
            #expect(result.status == .failed)
            #expect(result.issueCode == "workflow.issue.modelIdentityMismatch")
            #expect(await engine.requests.count == 1)
            #expect(releases == count)
            #expect(chat.selectedSession?.attempts.first == original)
            #expect(chat.selectedSession?.draft == "keep me")
            target = result.id
        }
        let failed = try #require(chat.selectedSession?.attempts.last)
        let fork = try chat.forkSession(id, leafID: failed.assistantMessageID)
        do {
            try await chat.reproduce(failed.id, sessionID: fork)
            Issue.record("Replayed without the source receipt")
        } catch let error as DIssue {
            #expect(error.code == "workflow.issue.modelIdentityMismatch")
        }
        #expect(await engine.requests.count == 1)
        try chat.selectSession(id)
        selected = a
        try await chat.reproduce(target, sessionID: id)
        await chat.waitForCompletion()
        #expect(chat.selectedSession?.attempts.last?.status == .completed)
        #expect(await engine.requests.last?.model.installationID == a.rawValue)
        selected = b
        try await chat.sendAfterDraft("new question", sessionID: id)
        #expect(await engine.requests.count == 3)
        #expect(await engine.requests.last?.model.installationID == b.rawValue)
        try await chat.prepareForTermination()
        try await store.close()
    }

    @Test func replayMissingAttemptDoesNotClaimMissingParametersOrSubmit() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(); try configure(chat, session: id)
        try chat.updateDraft("Preserve this draft", sessionID: id)
        let before = chat.state
        await #expect(throws: DIssue("尝试记录已丢失。", code: "chat.error.missingAttempt")) {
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
            await #expect(throws: DIssue("seed 需要完整 UInt64 十进制整数。", code: "workflow.issue.seedUInt64Required")) {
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
            serviceCalls += 1; throw DIssue("Unexpected inference service request")
        }
        await reader.load()
        #expect(reader.isLoaded)
        let before = reader.state
        await #expect(throws: DIssue("旧尝试缺少可重现的冻结参数或种子，不能按当前设置冒充重现。", code: "chat.error.replayMissingParameters")) {
            try await reader.reproduce(original.id, sessionID: id)
        }
        #expect(reader.state == before && reader.selectedSession?.draft == "Keep unsent input")
        #expect(serviceCalls == 0)
        #expect(await engine.requests.count == 1)
        try await store.close()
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
        try await waitForTestState(.milliseconds(500), onTimeout: { Issue.record($0) }) { started }
        #expect(started)
        try chat.setDeleted(true, sessionID: id)
        release.signal(); await blocker.value
        await #expect(throws: (any Error).self) { try await submission.value }
        #expect(await engine.requests.isEmpty)
        #expect(chat.selectedSession?.attempts.isEmpty == true)
        try await chat.flush(); try await store.close()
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
        let reopened = ChatController(store: store) { throw DIssue("No new request") }
        reopened.onPersistedTerminal = { notices.append($0) }; await reopened.load()
        #expect(notices.count == 1)
        #expect(try await chat.runFeedback(for: notices[0]).generationTokens == nil)
        #expect(await engine.requests.count == 1)
        try await store.close()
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
        let rejected = ChatController(store: store) { throw DIssue("unexpected inference") }
        await rejected.load()
        #expect(!rejected.isLoaded)
        try chat.rename(try #require(chat.selectedSession?.id), title: "changed locally")
        await #expect(throws: (any Error).self) { try await chat.flush() }
        #expect(try Data(contentsOf: sidecar) == unknown)
        try await store.close()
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
        try await waitForTestState(.milliseconds(2000), poll: .milliseconds(10), onTimeout: { Issue.record($0) }) { await engine.cancellations > 0 }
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
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([first]) }
        #expect(chat.hasUnsavedResult(answer.id) && chat.hasUnwrittenChanges)
        let saved = root.appendingPathComponent("last.dbackup")
        let ticket = try await chat.exportSessionPackage(sessionID: id, to: saved)
        let receipt = try #require(ticket)
        try await chat.reloadExportedSessions([receipt])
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

    @Test func computeContentionRetainsTheOwnerReason() {
        for preparing in [true, false] {
            let issue = DIssue.presentation(for: InferenceFailure.executionBusy(preparingModel: preparing))
            #expect(issue?.code == (preparing ? "workflow.failure.modelPreparationBusy" : "workflow.failure.executionBusy"))
        }
        #expect(DIssue.presentation(for: InferenceFailure.backendFailed("other"))?.code == "workflow.failure.backendFailed")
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
            throw DIssue("Injected publication failure")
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
            try await chat.reloadExportedSessions([receipt])
            #expect(chat.pendingSaveAttemptID == nil && chat.saveIssue == nil && !chat.hasUnwrittenChanges)
            #expect(chat.selectedSession?.attempts.first?.status == .interrupted)
            #expect(try await store.chatState() == original)
            try await chat.prepareForTermination()
        }
        #expect(await engine.requests.count == 1)
        try await store.close(preserveExternalChanges: true)
        #expect(try Data(contentsOf: url) == external)
    }
}
