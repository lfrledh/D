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
        await #expect(throws: DIssue.self) { try await chat.prepareForTermination() }
        try originalManifest.write(to: manifest, options: .atomic)
        await chat.retrySave()
        #expect(chat.pendingSaveAttemptID == nil && chat.saveIssue == nil)
        #expect(chat.state.sessions.first?.attempts.first?.status == .completed)
        #expect(await engine.requests.count == 1)
        try await chat.prepareForTermination()
        try await store.close(preserveExternalChanges: true)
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
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.reloadExportedSessions([receipt]) }
        #expect(try Data(contentsOf: sidecar) == changed)
        try original.write(to: sidecar, options: .atomic)
        let moved = root.appendingPathComponent("moved.dbackup")
        try FileManager.default.moveItem(at: backup, to: moved)
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([receipt]) }
        #expect(chat.selectedSession?.draft == "rescue this draft" && chat.hasUnwrittenChanges)
        try FileManager.default.moveItem(at: moved, to: backup)
        try await chat.reloadExportedSessions([receipt])
        #expect(chat.selectedSession?.draft == "saved" && !chat.hasUnwrittenChanges && chat.saveIssue == nil)
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([receipt]) }
        #expect(await owner.requestClose())
        #expect(owner.currentStore == nil)
        #expect(try Data(contentsOf: url) == external)
        #expect(try Data(contentsOf: sidecar) == original)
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
        // Poll the atomic index, not pages belonging to a revision that autosave may be retiring.
        // No other writer is active while A is gated. Decode and verify the published revision below.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let published = try JSONDecoder().decode(ChatLedger.Index.self, from: Data(contentsOf: file))
            if published.header.sessions.first(where: { $0.id == b })?.draft == draft { break }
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
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([a]) }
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

    @Test func admissionRejectsOversizedFrozenRequestWithoutLosingDraft() async throws {
        let (store, engine, chat) = try await fixture()
        let id = try chat.newSession(initialDraft: "Please keep this draft")
        try configure(chat, session: id)
        try await chat.flush()
        var filled = chat.state
        filled.sessions.append(ChatSession(title: "History"))
        try fillChatStorageForTest(&filled, after: filled.revision, paddingSession: 1)
        _ = try await store.saveChatState(filled, expectedRevision: chat.state.revision)
        let reopened = ChatController(store: store) { throw DIssue("Unexpected dispatch") }
        await reopened.load()
        do {
            try await reopened.send(sessionID: id)
            Issue.record("Admitted an unsavable request")
        } catch let issue as DIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        #expect(reopened.selectedSession?.draft == "Please keep this draft")
        #expect(reopened.selectedSession?.attempts.isEmpty == true && !reopened.hasUnwrittenChanges)
        #expect(await engine.requests.isEmpty)
        try await reopened.prepareForTermination()
        try await store.close()
    }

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
        await #expect(throws: DIssue.self) { try await chat.flush() }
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
}
