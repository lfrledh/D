import Foundation
import Testing
@testable import DWorkbench

@Suite("Recoverable single session package", .serialized) @MainActor
struct ChatSessionPackageTests {
    @Test func wholeTreeRestoresIndependentlyWithoutOtherSessionOrQuickDraft() async throws {
        let (root, store, chat) = try await fixture()
        let selected = try chat.newSession(title: "Selected 中文 👩🏽‍🎨")
        let parent = try await store.publishWorkflowAsset(data: Data("original source".utf8), mediaType: "text/plain", name: "source", operationID: "fixture").record.reference
        let first = try await chat.saveArtifact(.init(sessionID: selected, title: "Versioned", kind: .code, text: "print(1)", source: parent))
        var next = try first.revised(); next.text = "print(2)"
        _ = try await chat.saveArtifact(next)
        try chat.updateDraft("unsent selected", sessionID: selected)
        try await chat.addAttachment(parent, name: "source", sessionID: selected)
        let other = try chat.newSession(title: "Unrelated CANARY")
        try chat.updateDraft("CANARY unrelated secret", sessionID: other)
        _ = try await chat.saveArtifact(.init(sessionID: other, title: "Other", kind: .code, text: "CANARY artifact"))
        try await chat.flush()
        // Two roots are legitimate branches; no inference or selected-path flattening.
        var state = chat.state
        let index = try #require(state.sessions.firstIndex { $0.id == selected })
        let a = ChatMessage(parentID: nil, role: .user, text: "branch a")
        let b = ChatMessage(parentID: nil, role: .user, text: "branch b")
        state.sessions[index].messages = [a, b]; state.sessions[index].selectedLeafID = b.id
        // Reviewing a suggestion must survive export even before another request uses it.
        let source = try ChatContextSource.capture(session: state.sessions[index], coveredMessageIDs: [b.id])
        let projectID = await store.snapshot().id
        let suggestion = try ChatMemoryEntry.suggestion(text: "记忆 e\u{301} 👩🏽‍🎨", scope: .project(projectID), source: source)
        let approved = try suggestion.approved()
        let unused = try ChatMemoryEntry.manual(text: "CANARY unrelated project memory", scope: approved.scope)
        state.memoryEntries = [suggestion, approved, unused]
        _ = try await store.saveChatState(state, expectedRevision: state.revision)
        let before = try await store.chatState(), manifestBefore = await store.snapshot()
        let plan = try await store.chatSessionBackupPlan(sessionID: selected, expectedChatRevision: before.revision)
        #expect(plan.files.filter { $0.relativePath == "quick-chat.json" }.count == 1)
        #expect(!plan.files.contains { $0.relativePath == "quick-creation.json" })
        #expect(!plan.files.compactMap(\.data).contains { String(decoding: $0, as: UTF8.self).contains("CANARY") })
        let backup = root.appendingPathComponent("Session.dbackup")
        _ = try await ProjectBackup.create(plan, at: backup)
        await #expect(throws: (any Error).self) { _ = try await ProjectBackup.create(plan, at: backup) }
        #expect(try await store.chatState() == before)
        #expect(await store.snapshot() == manifestBefore)
        try await store.close()
        try FileManager.default.moveItem(at: store.rootURL, to: root.appendingPathComponent("Original-preserved.dproject"))
        let destination = root.appendingPathComponent("Restored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination), restoredChat = try await restored.chatState()
        #expect(restoredChat.sessions.count == 1 && restoredChat.selectedSessionID == selected)
        #expect(restoredChat.sessions[0].messages == [a, b])
        #expect(restoredChat.sessions[0].draft == "unsent selected")
        #expect(restoredChat.sessions[0].artifacts?.count == 2)
        #expect(restoredChat.sessions[0].memoryScopes == [])
        #expect(restoredChat.memoryEntries == [suggestion, approved])
        #expect(try await restored.workflowText(parent) == "original source")
        #expect(try await restored.workflowText(#require(first.output)) == "print(1)")
        #expect(await restored.snapshot().effectiveInstanceID != manifestBefore.effectiveInstanceID)
        #expect(await restored.snapshot().assets.count == 3)
        try await restored.close()
    }
    @Test func sourceMutationAfterSnapshotFailsWithoutPublishingPackage() async throws {
        let (root, store, chat) = try await fixture()
        let id = try chat.newSession()
        let content = try await chat.saveArtifact(.init(sessionID: id, title: "keep", kind: .plainText, text: "original"))
        let plan = try await chat.sessionBackupPlan(sessionID: id)
        let source = try #require(plan.files.first { $0.sourceURL != nil }?.sourceURL)
        try Data("changed fixture".utf8).write(to: source)
        let destination = root.appendingPathComponent("Rejected.dbackup")
        await #expect(throws: (any Error).self) { _ = try await ProjectBackup.create(plan, at: destination) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(chat.selectedSession?.artifacts?.first?.id == content.id)
        try await store.close()
    }
    @Test func staleSnapshotRejectsAndUnrelatedMissingAssetDoesNotBlockSelectedExport() async throws {
        let (_, store, chat) = try await fixture()
        let id = try chat.newSession()
        try chat.updateDraft("Selected", sessionID: id); try await chat.flush()
        let old = chat.state.revision
        try chat.updateDraft("Changed", sessionID: id); try await chat.flush()
        await #expect(throws: (any Error).self) { _ = try await store.chatSessionBackupPlan(sessionID: id, expectedChatRevision: old) }
        let extra = try await store.publishWorkflowAsset(data: Data("unrelated".utf8), mediaType: "text/plain", name: "unrelated", operationID: "fixture").record.reference
        let entry = try #require(await store.snapshot().assets.first { $0.id == extra.assetID })
        let path = store.rootURL.appendingPathComponent(entry.relativePath)
        try FileManager.default.moveItem(at: path, to: path.deletingLastPathComponent().appendingPathComponent("preserved-missing.txt"))
        let plan = try await chat.sessionBackupPlan(sessionID: id)
        #expect(plan.files.count == 3 && plan.missing.isEmpty)
        try await store.close()
    }
    @Test func sameRevisionExternalEditIsRejectedWithoutReauthorizingLoadedState() async throws {
        let (_, store, chat) = try await fixture()
        let id = try chat.newSession(); try chat.updateDraft("visible", sessionID: id); try await chat.flush()
        var external = chat.state; external.sessions[0].draft = "unseen external edit"
        let bytes = try JSONEncoder().encode(external), url = store.rootURL.appendingPathComponent("quick-chat.json")
        try bytes.write(to: url)
        await #expect(throws: (any Error).self) { _ = try await chat.sessionBackupPlan(sessionID: id) }
        #expect(chat.selectedSession?.draft == "visible")
        #expect(try Data(contentsOf: url) == bytes)
        try await store.close()
    }
    @Test func r5DetachedReceiptCannotReleaseOtherEdits() async throws {
        let (root, store, chat) = try await fixture()
        let other = try chat.newSession()
        let id = try chat.newSession()
        try await chat.flush()
        var manifest = await store.snapshot()
        manifest.name = "Changed"
        let path = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let changed = try ProjectFiles.manifestData(manifest)
        try changed.write(to: path, options: .atomic)
        try chat.updateDraft("not in this backup", sessionID: other)
        try chat.updateDraft("in this backup", sessionID: id)
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.flush() }
        let snapshot = chat.state
        let ticket = try await chat.exportSessionPackage(sessionID: id, to: root.appendingPathComponent("one.dbackup"))
        let receipt = try #require(ticket)
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSession(receipt) }
        #expect(chat.state == snapshot && chat.hasUnwrittenChanges && chat.saveIssue != nil)
        #expect(try Data(contentsOf: path) == changed)
        try await store.close(preserveExternalChanges: true)
    }
    @Test func r51RecoverySealRejectsAnInPlaceEditAfterHashing() async throws {
        let (root, store, chat) = try await fixture()
        let a = try chat.newSession(initialDraft: "only in backup")
        try await chat.flush()
        let url = root.appendingPathComponent("inplace.dbackup")
        let plan = try await chat.sessionBackupPlan(sessionID: a)
        let receipt = try await ProjectBackup.create(plan, at: url)
        let verified = try await ProjectBackup.verifyRecoveryContents(at: url, id: receipt.id, plan: plan)
        try verified.checkUnchanged(plan, at: url)
        let input = try #require(plan.files.first { $0.relativePath == "quick-chat.json" })
        let file = url.appendingPathComponent(input.relativePath)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data([0xff]))
        try handle.close()
        #expect(throws: ProjectStoreError.externalModification) { try verified.checkUnchanged(plan, at: url) }
        try await store.close()
    }

    @Test func r51RecoveryNeedsFreshAndIntactPackagesTogether() async throws {
        let (root, store, chat) = try await fixture()
        let a = try chat.newSession()
        let b = try chat.newSession()
        try await chat.flush()
        let path = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        var manifest = await store.snapshot()
        manifest.name = "external project"
        let external = try ProjectFiles.manifestData(manifest)
        try external.write(to: path, options: .atomic)
        try chat.updateDraft("local one", sessionID: a)
        try chat.updateDraft("local two", sessionID: b)
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.flush() }
        #expect(Set(try await chat.conflictRecoverySessions()) == [a, b])
        let one = root.appendingPathComponent("one.dbackup")
        let two = root.appendingPathComponent("two.dbackup")
        let first = try #require(try await chat.exportSessionPackage(sessionID: a, to: one))
        // Cancelling the second save leaves the first backup and both drafts.
        await #expect(throws: (any Error).self) { try await chat.prepareForTermination() }
        let second = try #require(try await chat.exportSessionPackage(sessionID: b, to: two, following: first))
        let before = chat.state
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([first, first]) }
        try FileManager.default.moveItem(at: one, to: root.appendingPathComponent("original.dbackup"))
        try FileManager.default.copyItem(at: two, to: one)
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([first, second]) }
        #expect(chat.state == before && chat.hasUnwrittenChanges)
        // Saving is blocked in this window. Even the attempted late edit
        // cannot discharge the drafts. A new external edit invalidates both receipts.
        #expect(throws: WorkflowIssue.self) { try chat.updateDraft("later edit", sessionID: a) }
        manifest.name = "another external update"
        let latest = try ProjectFiles.manifestData(manifest)
        try latest.write(to: path, options: .atomic)
        let third = try #require(try await chat.exportSessionPackage(sessionID: a, to: root.appendingPathComponent("three.dbackup")))
        await #expect(throws: (any Error).self) { try await chat.reloadExportedSessions([third, second]) }
        #expect(chat.state.sessions.first(where: { $0.id == a })?.draft == "local one")
        #expect(chat.hasUnwrittenChanges)
        let fourth = try #require(try await chat.exportSessionPackage(sessionID: b,
            to: root.appendingPathComponent("four.dbackup"), following: third))
        try await chat.reloadExportedSessions([third, fourth])
        try await chat.prepareForTermination()
        #expect(try Data(contentsOf: path) == latest)
        try await store.close(preserveExternalChanges: true)
    }

    @Test func r5ConflictRescuesOnlyRequiredAttachments() async throws {
        let (root, store, chat) = try await fixture()
        let id = try chat.newSession()
        let required = try await store.publishWorkflowAsset(data: Data("required".utf8), mediaType: "text/plain",
            name: "needed", operationID: "fixture").record.reference
        let extra = try await store.publishWorkflowAsset(data: Data("other".utf8), mediaType: "text/plain",
            name: "unrelated", operationID: "fixture").record.reference
        _ = try await chat.addAttachment(required, name: "needed", sessionID: id)
        try await chat.flush()
        var manifest = await store.snapshot()
        manifest.name = "Changed"
        let path = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
        let changed = try ProjectFiles.manifestData(manifest)
        try changed.write(to: path, options: .atomic)
        try chat.updateDraft("retain this edit", sessionID: id)
        await #expect(throws: ProjectStoreError.externalModification) { try await chat.flush() }
        let backup = root.appendingPathComponent("recover.dbackup")
        let requiredFile = store.rootURL.appendingPathComponent(try #require(manifest.assets.first { $0.id == required.assetID }).relativePath)
        let extraFile = store.rootURL.appendingPathComponent(try #require(manifest.assets.first { $0.id == extra.assetID }).relativePath)
        let away = root.appendingPathComponent("needed-offline")
        try FileManager.default.moveItem(at: requiredFile, to: away)
        try FileManager.default.moveItem(at: extraFile, to: root.appendingPathComponent("extra-offline"))
        do {
            _ = try await chat.exportSessionPackage(sessionID: id, to: backup)
            Issue.record("missing input accepted")
        } catch let error as WorkflowIssue {
            #expect(error.code == "project.failure.requiredArchiveAssets")
        }
        #expect(!FileManager.default.fileExists(atPath: backup.path))
        try FileManager.default.moveItem(at: away, to: requiredFile)
        let inside = store.rootURL.appendingPathComponent("invalid.dbackup")
        await #expect(throws: ProjectStoreError.self) { _ = try await chat.exportSessionPackage(sessionID: id, to: inside) }
        #expect(!FileManager.default.fileExists(atPath: inside.path))
        let ticket = try await chat.exportSessionPackage(sessionID: id, to: backup)
        let receipt = try #require(ticket)
        #expect(receipt.needsReload && chat.hasUnwrittenChanges)
        await #expect(throws: (any Error).self) { try await chat.retireArchivedSession(receipt) }
        try await chat.reloadExportedSession(receipt)
        #expect(chat.selectedSession?.draft == "" && !chat.hasUnwrittenChanges && chat.saveIssue == nil)
        try await chat.prepareForTermination()
        #expect(try Data(contentsOf: path) == changed)
        try await store.close(preserveExternalChanges: true)
        let url = root.appendingPathComponent("recover.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: url)
        let restored = try await ProjectStore.open(at: url)
        var snapshot = try await restored.chatState()
        #expect(snapshot.sessions.first?.draft == "retain this edit")
        #expect(try await restored.workflowText(required) == "required")
        #expect(await restored.snapshot().assets.map(\.id) == [required.assetID])
        snapshot.sessions[0].draft += " and continue"
        _ = try await restored.saveChatState(snapshot, expectedRevision: snapshot.revision)
        let next = root.appendingPathComponent("second.dbackup")
        _ = try await restored.createBackup(at: next)
        try await restored.close()
        let nextURL = root.appendingPathComponent("second.dproject")
        _ = try await ProjectStore.restoreBackup(at: next, to: nextURL)
        let reopened = try await ProjectStore.open(at: nextURL)
        #expect(try await reopened.chatState().sessions.first?.draft == "retain this edit and continue")
        #expect(try await reopened.workflowText(required) == "required")
        try await reopened.close()
    }
    @Test func microphoneOriginalAndTranscriptRestoreWithRealOrigin() async throws {
        let (root, store, chat) = try await fixture()
        let capture = try await store.reserveAudioCapture(name: "recorded fixture")
        let url = try await store.audioCaptureURL(id: capture.id)
        try AudioTestMedia.writePCM(to: url, samples: [[-0.25, 0, 0.25]], sampleRate: 8_000, bitDepth: 32, floatingPoint: true)
        _ = try await store.finalizeAudioCapture(id: capture.id)
        let original = try await store.pinWorkflowAsset(capture.id)
        let transcript = try await store.publishWorkflowAsset(data: Data("transcript fixture, not real ASR".utf8), mediaType: "text/plain",
            name: "transcript", parents: [original], operationID: "d.chat.transcribe").record.reference
        let id = try chat.newSession(); _ = try await chat.addAttachment(transcript, name: "transcript", sessionID: id)
        let backup = root.appendingPathComponent("Recorded.dbackup")
        let plan = try await chat.sessionBackupPlan(sessionID: id)
        _ = try await ProjectBackup.create(plan, at: backup)
        try await store.close()
        try FileManager.default.moveItem(at: store.rootURL, to: root.appendingPathComponent("Recorded-original-preserved.dproject"))
        let restoredURL = root.appendingPathComponent("Recorded-restored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: restoredURL)
        let restored = try await ProjectStore.open(at: restoredURL)
        let asset = try #require(await restored.snapshot().assets.first { $0.id == original.assetID })
        #expect(asset.metadata.audio?.origin == .microphone && asset.relativePath == capture.relativePath)
        #expect(try await restored.workflowData(original).count > 0)
        #expect(try await restored.workflowText(transcript) == "transcript fixture, not real ASR")
        try await restored.close()
    }
    private func fixture() async throws -> (URL, ProjectStore, ChatController) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("ChatPackage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Original.dproject"), name: "Package")
        let chat = ChatController(store: store) { throw WorkflowIssue("No inference") }
        await chat.load(); return (root, store, chat)
    }
}
