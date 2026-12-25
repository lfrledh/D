import Foundation
import Testing
@testable import DWorkbench

// Keep these reproducers runnable with the original controller/store APIs.
@Suite(.serialized) @MainActor
struct HistoryRetirementTests {
    func makeStore() async throws -> ProjectStore {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("Retire-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try await ProjectStore.create(at: root.appendingPathComponent("source.dproject"), name: "Retire")
    }

    func chatFixture() async throws -> (ProjectStore, ChatController, URL, ChatController.RecoveryReceipt) {
        let store = try await makeStore()
        var original = ChatState()
        original.sessions = (0..<512).map { ChatSession(title: "Session \($0)") }
        let id = original.sessions[0].id
        original.sessions[0].draft = "保留未发送草稿"
        // The other-writer fault replaces this with an equally sized "External".
        original.sessions[1].draft = "Internal"
        original.selectedSessionID = id
        try fillChatStorageForTest(&original, after: 0, paddingSession: 2)
        try await store.saveChatState(original, expectedRevision: 0)
        let chat = ChatController(store: store) { throw WorkflowIssue("Unexpected inference") }
        await chat.load()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("chat.dbackup")
        let receipt = try #require(try await chat.exportSessionPackage(sessionID: id, to: backup))
        try #require(!receipt.needsReload && !receipt.isDetached && !receipt.independentFiles)
        return (store, chat, backup, receipt)
    }

    func quickFixture() async throws -> (ProjectStore, QuickGenerationController, URL, UUID) {
        let store = try await makeStore()
        let seed = QuickGenerationController(store: store) { throw WorkflowIssue("Unexpected inference") }
        await seed.load()
        try #require(seed.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:A"))
        try await seed.flush()
        let draft = try #require(seed.draft)
        var ledger = seed.state
        let id = UUID()
        ledger.runs = [QuickRunRecord(id: id, draft: draft, createdAt: Date(), status: .failed,
                                      outputs: [:], candidates: [], issue: "保留失败输入")]
        try await store.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        let quick = QuickGenerationController(store: store) { throw WorkflowIssue("Unexpected inference") }
        await quick.load()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("run.dbackup")
        return (store, quick, backup, id)
    }

    private func failFirstWrite(in store: ProjectStore, backup: URL,
                                retire: @MainActor () async throws -> Void) async throws {
        let files = FileManager.default, path = store.rootURL.path
        let mode = try #require(files.attributesOfItem(atPath: path)[.posixPermissions])
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? files.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
        do {
            try await retire()
            Issue.record("Retirement succeeded with a read-only source directory")
        } catch let error as ProjectStoreError {
            #expect(WorkflowIssue.presentation(for: error)?.code == "project.failure.systemError")
        }
        try files.moveItem(at: backup, to: backup.appendingPathExtension("offline"))
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    @Test func r5ChatFirstWriteFailureCannotQueueRemovalForAutosave() async throws {
        let (store, chat, backup, receipt) = try await chatFixture()
        let original = chat.state
        let sidecar = store.rootURL.appendingPathComponent("quick-chat.json")
        let bytes = try Data(contentsOf: sidecar)
        try await failFirstWrite(in: store, backup: backup) {
            try await chat.retireArchivedSession(receipt)
        }
        #expect(chat.state == original && !chat.hasUnwrittenChanges)
        try await Task.sleep(for: .milliseconds(500))
        await chat.waitForAdmittedWrites()
        #expect(try Data(contentsOf: sidecar) == bytes)
        try await chat.flush()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.chatState() == original)
        try await reopened.close()
    }

    @Test func r5QuickFirstWriteFailureCannotLeakRemovalIntoNextFlush() async throws {
        let (store, quick, backup, id) = try await quickFixture()
        let original = quick.state
        let sidecar = store.rootURL.appendingPathComponent("quick-creation.json")
        let bytes = try Data(contentsOf: sidecar)
        var confirmed = false
        try await failFirstWrite(in: store, backup: backup) {
            try await quick.archiveRun(id, to: backup) { confirmed = true; return true }
        }
        #expect(confirmed)
        #expect(quick.state == original && !quick.hasUnwrittenChanges)
        try await quick.flush()
        #expect(try Data(contentsOf: sidecar) == bytes)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.quickCreationState() == original)
        try await reopened.close()
    }
}
