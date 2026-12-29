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
        let chat = ChatController(store: store) { throw DIssue("No inference in this test") }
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
        let restored = ChatController(store: reopened) { throw DIssue("unexpected inference") }
        await restored.load()
        #expect(restored.state.sessions.first?.attempts.first?.status == .interrupted)
        #expect(restored.state.sessions.first?.attempts.first?.rawText == "partial")
        if full {
            try #require(restored.saveIssueCode == "project.failure.chatRecordSizeLimit")
            let url = reopened.rootURL.deletingLastPathComponent().appendingPathComponent("interrupted.dbackup")
            let savedSidecar = reopened.rootURL.appendingPathComponent("quick-chat.json")
            let disk = try Data(contentsOf: savedSidecar)
            let receipt = try await restored.exportSessionPackage(sessionID: id, to: url)
            try await restored.reloadExportedSessions([try #require(receipt)])
            try await restored.prepareForTermination()
            #expect(restored.selectedSession?.attempts.first?.status == .interrupted)
            #expect(restored.selectedSession?.attempts.first?.rawText == "partial")
            #expect(try Data(contentsOf: savedSidecar) == disk)
        }
        #expect(await engine.requests.isEmpty)
        try await reopened.close()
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
        let reopened = ChatController(store: restored) { throw DIssue("Search must not create inference services") }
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
        let chat = ChatController(store: store) { throw DIssue("No inference") }
        await chat.load()
        let draft = String(repeating: "/", count: 32_768)
        try chat.updateDraft(draft, sessionID: session.id)
        await #expect(throws: DIssue.self) { try await chat.flush() }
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
            let loading = Task { try await chat.reloadExportedSessions([saved]) }
            try await waitForTestState(.milliseconds(400), poll: .milliseconds(2), onTimeout: { Issue.record($0) }) { chat.isBusy }
            try #require(chat.isBusy)
            // The store gate is held and the reload has entered its exclusive activity.
            try Data("changed".utf8).write(to: raw)
            release.signal()
            await blocker.value
            await #expect(throws: (any Error).self) { try await loading.value }
        } else {
            try Data("changed".utf8).write(to: raw)
            await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([saved]) }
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
        await #expect(throws: DIssue.self) { try await chat.flush() }
        let disk = try await store.chatState()
        #expect(disk.sessions[1] == second)
        let dest = store.rootURL.deletingLastPathComponent().appendingPathComponent("selected.dbackup")
        let receipt = try #require(try await chat.exportSessionPackage(sessionID: first.id, to: dest))
        try await chat.reloadExportedSessions([receipt])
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
        let live = ChatController(store: store) { throw DIssue("Unexpected request") }
        await live.load()
        try live.setWebOptions(options, sessionID: id)
        try await live.flush()
        options.allowed = false; options.automaticSearch = false
        try live.setWebOptions(options, sessionID: id)
        await #expect(throws: DIssue.self) { try await live.flush() }
        try #require(live.saveIssueCode == "project.failure.chatRecordSizeLimit")
        #expect(live.selectedSession?.webOptions?.allowed == false)
        let target = store.rootURL.deletingLastPathComponent().appendingPathComponent("revocation.dbackup")
        let ticket = try await live.exportSessionPackage(sessionID: id, to: target)
        try await live.reloadExportedSessions([try #require(ticket)])
        try await live.prepareForTermination()
        #expect(live.selectedSession?.webOptions?.allowed == false)
        try await store.close()
        let next = try await ProjectStore.open(at: store.rootURL)
        let cold = ChatController(store: next) { throw DIssue("Unexpected request") }
        await cold.load()
        #expect(cold.selectedSession?.webOptions?.allowed == false)
        #expect(cold.selectedSession?.webOptions?.automaticSearch == false)
        try await next.close()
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
        let chat = ChatController(store: store) { throw DIssue("Unexpected dispatch") }
        await chat.load()
        let fullBackup = store.rootURL.deletingLastPathComponent().appendingPathComponent("full.dbackup")
        let manual = try #require(try await chat.exportSessionPackage(sessionID: id, to: fullBackup))
        #expect(!manual.needsReload && !manual.independentFiles && !manual.isDetached)
        #expect(try await store.chatState() == chat.state)
        #expect(throws: DIssue.self) { try chat.newSession() }
        #expect(throws: DIssue.self) { try chat.forkSession(id) }
        #expect(chat.state.selectedSessionID == id && chat.state.sessions.count == 16)
        try chat.updateDraft(value.sessions[15].draft + "!", sessionID: id)
        #expect(throws: DIssue.self) { try chat.selectSession(value.sessions[0].id) }
        #expect(throws: DIssue.self) { try chat.setDeleted(true, sessionID: id) }
        #expect(chat.state.selectedSessionID == id)
        await #expect(throws: DIssue.self) { try await chat.flush() }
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

    @Test(arguments: R51Conflict.allCases)
    func r51PendingAnswerRecovery(_ scenario: R51Conflict) async throws {
        try await exercisePendingRecovery(scenario, owner: nil)
    }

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
            let failure = DIssue("manifest ENOSPC")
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
                try await live.reloadExportedSessions([receipt])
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
        try await live.reloadExportedSessions([try #require(ticket)])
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
        try await waitForTestState(.milliseconds(400), poll: .milliseconds(2), onTimeout: { Issue.record($0) }) { live.writingRevision != nil }
        try #require(live.writingRevision != nil)
        let reload = Task { try await live.reloadExportedSessions([receipt]) }
        try await waitForTestState(.milliseconds(400), poll: .milliseconds(2), onTimeout: { Issue.record($0) }) { live.isBusy }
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
        let chat = ChatController(store: store) { throw DIssue("Unexpected dispatch") }
        await chat.load()
        let before = chat.state
        try #require(chat.selectedSession?.draft == "")
        func rejectsSize(_ edit: () throws -> Void) throws {
            do { try edit(); Issue.record("Accepted an edit that cannot be saved") }
            catch let issue as DIssue { #expect(issue.code == "project.failure.chatRecordSizeLimit") }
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
            throw DIssue("Unexpected dispatch")
        }
        await chat.load()
        let before = chat.state
        do {
            try chat.newSession()
            Issue.record("Created a session despite the byte limit")
        } catch let issue as DIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        do {
            try chat.forkSession(id)
            Issue.record("Forked despite the byte limit")
        } catch let issue as DIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        do {
            try await chat.send(sessionID: id)
            Issue.record("Admitted an unsavable request")
        } catch let issue as DIssue {
            #expect(issue.code == "project.failure.chatRecordSizeLimit")
        }
        #expect(chat.state == before && !chat.hasUnwrittenChanges)
        #expect(chat.selectedSession?.draft == "记" && chat.selectedSession?.attempts.isEmpty == true)
        try chat.updateDraft("记x", sessionID: id)
        await #expect(throws: DIssue.self) { try await chat.flush() }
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
