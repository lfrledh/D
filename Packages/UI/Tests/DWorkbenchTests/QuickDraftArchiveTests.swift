import Foundation
import Testing
@testable import DWorkbench

@Suite(.serialized) @MainActor
struct QuickDraftArchiveTests {
    private func controller(_ store: ProjectStore) -> QuickGenerationController {
        QuickGenerationController(store: store) {
            Issue.record("Draft recovery requested inference")
            throw WorkflowIssue("Unexpected inference")
        }
    }

    private func fixture() async throws -> (ProjectStore, QuickGenerationController, URL) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("QuickDraft-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("source.dproject"), name: "Draft")
        let quick = controller(store)
        await quick.load()
        try #require(quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:A"))
        try await quick.flush()
        return (store, quick, root)
    }

    @Test func r5TamperArchivedDraftAfterFinalVerification() async throws {
        let (store, quick, root) = try await fixture()
        let chosen = try #require(quick.draft)
        let loaded = try await store.loadQuickCreationStateForWriting()
        let destination = root.appendingPathComponent("detached.dbackup")
        let draft = try await store.draftArchive(chosen, from: loaded.state, at: destination, token: loaded.token)
        let result = try await ProjectBackup.create(draft.plan, at: destination)
        let seal = try await ProjectBackup.verifyRecovery(at: destination, id: result.id, plan: draft.plan)
        let leaf = destination.appendingPathComponent("quick-creation.json")
        let fd = try FileHandle(forWritingTo: leaf)
        try fd.write(contentsOf: Data([0]))
        try fd.close()
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.commitDraftRemoval(draft, token: loaded.token, seal: seal)
        }
        #expect(try await store.quickCreationState() == loaded.state)
        try await store.close()
    }

    @Test func r5FullLedgerFreesOnlyChosenDraftAndRetriesOnceAfterReopen() async throws {
        let (store, seed, root) = try await fixture()
        var ledger = seed.state
        let first = try #require(seed.draft)
        for index in 1..<511 {
            var copy = first
            copy.id = "copy-\(index)"
            copy.node.id = UUID()
            ledger.drafts.append(copy)
        }
        ledger.runs = [.init(id: UUID(), draft: first, createdAt: Date(timeIntervalSince1970: 10),
                             status: .completed, outputs: [:], candidates: [], issue: nil)]
        try await store.saveQuickCreationState(ledger, expectedRevision: ledger.revision)
        let quick = controller(store)
        await quick.load()
        let last = try quick.appendProjectDraft(first)
        try await quick.flush()
        try #require(quick.state.drafts.count == 512)
        #expect(throws: (any Error).self) { try quick.appendProjectDraft(first) }
        quick.setParameter("task", value: .text("新的未生成稿"), draftID: first.id)
        quick.setFieldText("temperature", text: "0.", draftID: first.id)
        quick.setInput("content", value: .data(.text("原始输入")), draftID: first.id)
        let chosen = try #require(quick.state.drafts.first)
        let backup = root.appendingPathComponent("only.dbackup")
        try await quick.archiveDraft(chosen, to: backup) { true }
        #expect(quick.state.selectedDraftID == last && quick.state.drafts.count == 511)
        #expect(quick.state.runs == ledger.runs)
        try await quick.prepareForTermination()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let next = controller(reopened)
        await next.load()
        #expect(next.state == quick.state)
        #expect(!next.state.drafts.contains { $0.id == chosen.id })
        let id = try next.appendProjectDraft(first)
        try await next.flush()
        #expect(next.state.drafts.count == 512 && next.state.selectedDraftID == id)
        #expect(next.state.runs == ledger.runs)
        try await reopened.close()

        let target = root.appendingPathComponent("only.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: target)
        let copy = try await ProjectStore.open(at: target)
        let restored = controller(copy)
        await restored.load()
        #expect(restored.state.drafts == [chosen] && restored.draft == chosen)
        #expect(restored.state.runs.isEmpty && restored.textPresentation == .single)
        restored.setParameter("task", value: .text("继续编辑"), draftID: chosen.id)
        try await restored.flush()
        try await copy.close()
        let again = try await ProjectStore.open(at: target)
        #expect(try await again.quickCreationState().drafts.first?.node.parameters["task"] == .text("继续编辑"))
        try await again.close()
    }

    @Test func r5KeepTamperAndEditedBackToSameValueInvalidateConsent() async throws {
        let (store, quick, root) = try await fixture()
        let draft = try #require(quick.draft)
        let before = quick.state
        try await quick.archiveDraft(draft, to: root.appendingPathComponent("keep.dbackup")) { false }
        #expect(quick.state == before)
        let file = root.appendingPathComponent("moved.dbackup")
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(draft, to: file) {
                do { try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("away.dbackup")) }
                catch { Issue.record("Cannot move the fixture backup") }
                return true
            }
        }
        #expect(try await store.quickCreationState() == before)
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(draft, to: root.appendingPathComponent("changed.dbackup")) {
                quick.setAttempts(2, draftID: draft.id)
                quick.setAttempts(1, draftID: draft.id)
                return true
            }
        }
        try await quick.flush()
        #expect(quick.state.drafts == [draft])
        try await quick.archiveDraft(draft, to: root.appendingPathComponent("retry.dbackup")) { true }
        #expect(quick.draft == nil && quick.state.drafts.isEmpty)
        #expect(try await store.quickCreationState().drafts.isEmpty)
        try #require(quick.select(operationID: draft.node.operationID, modelID: "text:A"))
        let replacement = try #require(quick.draft)
        #expect(replacement.node.id != draft.node.id)
        #expect(!quick.replaceSampling([:], fieldText: [:], draftID: draft.id, nodeID: draft.node.id))
        #expect(quick.draft == replacement)
        try await quick.flush()
        try await store.close()
    }

    @Test func r5StaleSelectionUnsafeDestinationAndRevokedOwnerKeepDraft() async throws {
        let (store, quick, root) = try await fixture()
        let id = try #require(quick.draft?.id)
        quick.setParameter("task", value: .text("é"), draftID: id)
        let stale = try #require(quick.draft)
        quick.setParameter("task", value: .text("e\u{301}"), draftID: id)
        try await quick.flush()
        let current = try #require(quick.draft)
        let before = quick.state
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(stale, to: root.appendingPathComponent("stale.dbackup")) {
                Issue.record("An obsolete selection reached confirmation")
                return true
            }
        }
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(current, to: store.rootURL.appendingPathComponent("nested.dbackup")) {
                Issue.record("A backup inside the source project reached confirmation")
                return true
            }
        }
        var active = true
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(current, to: root.appendingPathComponent("switch.dbackup"),
                                         isCurrent: { active }) {
                active = false
                return true
            }
        }
        #expect(!active && !quick.isImporting)
        #expect(quick.state == before)
        #expect(try await store.quickCreationState() == before)
        try await store.close()
    }

    @Test func r5MissingAttachmentStopsBeforeConsentAndAllowsCorrectedRetry() async throws {
        let (store, quick, root) = try await fixture()
        let id = try #require(quick.draft?.id)
        let missing = WorkflowAssetReference(projectID: await store.snapshot().id, assetID: UUID(),
            kind: .image, sha256: String(repeating: "a", count: 64))
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        quick.setInput(port.id, value: .data(.list(element: .asset(.image), items: [.init(value: .asset(missing))])),
                       draftID: id)
        let chosen = try #require(quick.draft)
        let backup = root.appendingPathComponent("retry.dbackup")
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(chosen, to: backup) {
                Issue.record("Missing attachment reached confirmation")
                return true
            }
        }
        #expect(quick.draft == chosen && !quick.isImporting)
        #expect(!FileManager.default.fileExists(atPath: backup.path))
        quick.setInput(port.id, value: nil, draftID: id)
        let corrected = try #require(quick.draft)
        try await quick.archiveDraft(corrected, to: backup) { true }
        #expect(try await store.quickCreationState().drafts.isEmpty)
        try await store.close()
    }

    @Test func r5ExternalWriterWinsWithoutRemovingLiveDraft() async throws {
        let (store, quick, root) = try await fixture()
        let draft = try #require(quick.draft)
        let other = controller(store)
        await other.load()
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(draft, to: root.appendingPathComponent("conflict.dbackup")) {
                other.setAttempts(3, draftID: draft.id)
                do { try await other.flush() } catch { Issue.record("Fixture writer failed") }
                return true
            }
        }
        #expect(quick.draft == draft)
        #expect(try await store.quickCreationState().drafts.first?.attempts == 3)
        try await store.close()
    }

    @Test func r5OversizeUnwrittenEditsCanBeSeparatedWithoutTruncation() async throws {
        let (store, quick, root) = try await fixture()
        let first = try #require(quick.draft)
        let second = try quick.appendProjectDraft(first)
        try await quick.flush()
        let before = quick.state
        let text = String(repeating: "稿", count: 2_800_000)
        quick.setParameter("task", value: .text(text), draftID: first.id)
        quick.setParameter("task", value: .text(text), draftID: second)
        await #expect(throws: (any Error).self) { try await quick.flush() }
        #expect(try await store.quickCreationState() == before)
        let chosen = try #require(quick.draft)
        let backup = root.appendingPathComponent("oversize.dbackup")
        try await quick.archiveDraft(chosen, to: backup) { true }
        #expect(quick.saveIssue == nil && quick.draft?.id == first.id)
        #expect(try await store.quickCreationState().drafts.first?.node.parameters["task"]?.string == text)
        try await store.close()
        let target = root.appendingPathComponent("oversize.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: target)
        let copy = try await ProjectStore.open(at: target)
        #expect(try await copy.quickCreationState().drafts == [chosen])
        try await copy.close()
    }
}
