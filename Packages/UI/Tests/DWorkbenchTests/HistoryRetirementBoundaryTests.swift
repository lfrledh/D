#if DEBUG
import Foundation
import Testing
@testable import DWorkbench

extension HistoryRetirementTests {
    private func expectFailure(at point: ProjectStore.RetirementCheckpoint,
                               inject: @escaping @Sendable () throws -> Void,
                               retire: @MainActor () async throws -> Void) async {
        await #expect(throws: (any Error).self) {
            try await ProjectStore.retirementFault.withValue({ stage in
                if stage == point { try inject() }
            }) { try await retire() }
        }
    }

    private nonisolated static func corrupt(_ url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data([0]))
    }

    // The store is on its own executor. Admit a real editor mutation before
    // it returns the new revision, without racing a sleep against the write.
    private nonisolated static func editWhilePublishing(_ edit: @escaping @MainActor @Sendable () throws -> Void) throws {
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            defer { done.signal() }
            do { try edit() } catch { Issue.record(error) }
        }
        guard done.wait(timeout: .now() + 5) == .success else {
            Issue.record("Late editor did not run")
            throw WorkflowIssue("Timeout")
        }
    }

    @Test func r5ChatLateDraftSurvivesRetirementAndFlush() async throws {
        let (store, chat, _, receipt) = try await chatFixture()
        let id = try #require(chat.state.selectedSessionID)
        await expectFailure(at: .published, inject: {
            try Self.editWhilePublishing { try chat.updateDraft("晚到", sessionID: id) }
        }) {
            try await chat.retireArchivedSession(receipt)
        }
        #expect(chat.selectedSession?.draft == "晚到" && chat.state.sessions.count == 512)
        try await chat.flush()
        #expect(try await store.chatState() == chat.state)
        try await store.close()
    }

    @Test func r5QuickLateNavigationSurvivesRetirementAndFlush() async throws {
        let (store, quick, backup, id) = try await quickFixture()
        await expectFailure(at: .published, inject: {
            try Self.editWhilePublishing { quick.selectCategory(.image) }
        }) {
            try await quick.archiveRun(id, to: backup) { true }
        }
        #expect(quick.category == .image && quick.state.runs.first?.id == id)
        try await quick.flush()
        #expect(try await store.quickCreationState() == quick.state)
        try await store.close()
    }

    @Test func r5ChatRechecksBackupContentsAtSourceRename() async throws {
        let (store, chat, backup, receipt) = try await chatFixture()
        let original = chat.state
        let leaf = backup.appendingPathComponent("quick-chat.json")
        await expectFailure(at: .beforeVerification, inject: { try Self.corrupt(leaf) }) {
            try await chat.retireArchivedSession(receipt)
        }
        #expect(try Data(contentsOf: leaf).first == 0)
        #expect(chat.state == original && !chat.hasUnwrittenChanges)
        try await chat.flush()
        #expect(try await store.chatState() == original)
        try await store.close()
    }

    @Test func r5QuickRechecksBackupContentsAtSourceRename() async throws {
        let (store, quick, backup, id) = try await quickFixture()
        let original = quick.state
        let leaf = backup.appendingPathComponent("quick-creation.json")
        await expectFailure(at: .beforeVerification, inject: { try Self.corrupt(leaf) }) {
            try await quick.archiveRun(id, to: backup) { true }
        }
        #expect(try Data(contentsOf: leaf).first == 0)
        #expect(quick.state == original && !quick.hasUnwrittenChanges)
        try await quick.flush()
        #expect(try await store.quickCreationState() == original)
        try await store.close()
    }

    @Test func r5ChatUnconfirmedPublicationRestoresOnlyOverOwnBytes() async throws {
        let (store, chat, backup, receipt) = try await chatFixture()
        let original = chat.state
        await expectFailure(at: .published, inject: { throw WorkflowIssue("sync") }) {
            try await chat.retireArchivedSession(receipt)
        }
        #expect(try await store.chatState().sessions.count == 511)
        #expect(chat.state == original && chat.hasUnwrittenChanges && chat.saveIssue != nil)
        try FileManager.default.moveItem(at: backup, to: backup.appendingPathExtension("offline"))
        await chat.retrySave()
        #expect(chat.saveIssue == nil && !chat.hasUnwrittenChanges)
        #expect(try await store.chatState().sessions == original.sessions)
        try await store.close()
    }

    @Test func r5QuickUnconfirmedPublicationRestoresOnlyOverOwnBytes() async throws {
        let (store, quick, backup, id) = try await quickFixture()
        let original = quick.state
        await expectFailure(at: .published, inject: { throw WorkflowIssue("sync") }) {
            try await quick.archiveRun(id, to: backup) { true }
        }
        #expect(try await store.quickCreationState().runs.isEmpty)
        #expect(quick.state == original && quick.saveIssue != nil)
        try FileManager.default.moveItem(at: backup, to: backup.appendingPathExtension("offline"))
        await quick.retrySave()
        #expect(quick.saveIssue == nil)
        #expect(try await store.quickCreationState().runs == original.runs)
        try await store.close()
    }

    @Test func r5ChatOtherWriterAfterRenameWinsOverRetry() async throws {
        let (store, chat, _, receipt) = try await chatFixture()
        let original = chat.state
        let path = store.rootURL.appendingPathComponent("quick-chat.json")
        var other = original
        other.revision += 1
        other.sessions[1].draft = "External"
        let bytes = try JSONEncoder().encode(other)
        await expectFailure(at: .published, inject: { try bytes.write(to: path, options: .atomic) }) {
            try await chat.retireArchivedSession(receipt)
        }
        #expect(chat.state == original)
        await #expect(throws: (any Error).self) { try await chat.flush() }
        #expect(try Data(contentsOf: path) == bytes)
        try await store.close(preserveExternalChanges: true)
    }

    @Test func r5QuickOtherWriterAfterRenameWinsOverRetry() async throws {
        let (store, quick, backup, id) = try await quickFixture()
        let original = quick.state
        let path = store.rootURL.appendingPathComponent("quick-creation.json")
        var other = original
        other.revision += 1
        other.drafts[0].attempts = 2
        let bytes = try other.checkedPublication()
        await expectFailure(at: .published, inject: { try bytes.write(to: path, options: .atomic) }) {
            try await quick.archiveRun(id, to: backup) { true }
        }
        #expect(quick.state == original)
        await #expect(throws: (any Error).self) { try await quick.flush() }
        #expect(try Data(contentsOf: path) == bytes)
        try await store.close(preserveExternalChanges: true)
    }
}
#endif
