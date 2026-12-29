import DTestSupport
import Foundation
import Testing
@testable import DWorkbench

@Suite(.serialized) @MainActor
struct QuickDraftArchiveTests {
    private func controller(_ store: ProjectStore) -> QuickGenerationController {
        QuickGenerationController(store: store) {
            Issue.record("Draft recovery requested inference")
            throw DIssue("Unexpected inference")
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

    @Test func r5AllDraftPathsRecheckedAfterLastDigest() async throws {
        let (store, quick, root) = try await fixture()
        let loaded = try await store.loadQuickCreationStateForWriting()
        let chosen = try #require(quick.draft)
        var archives = [VerifiedQuickDraftArchive]()
        for name in ["first", "last"] {
            let destination = root.appendingPathComponent(name + ".dbackup")
            let draft = try await store.draftArchive(chosen, from: loaded.state, at: destination, token: loaded.token)
            let receipt = try await ProjectBackup.create(draft.plan, at: destination)
            let seal = try await ProjectBackup.verifyRecovery(at: destination, id: receipt.id, plan: draft.plan)
            let removal = try #require(draft.removal)
            archives.append(.init(destination: destination, plan: draft.plan, pointer: removal.pointer, id: receipt.id, seal: seal))
        }
        try ProjectBackup.requireDraftArchives(archives)
        var moved = false
        #expect(throws: (any Error).self) {
            try ProjectBackup.requireDraftArchives(archives) { index in
                if index == 1 {
                    try FileManager.default.moveItem(at: archives[0].destination, to: root.appendingPathComponent("moved.dbackup"))
                    moved = true
                }
            }
        }
        #expect(moved)
        #expect(try await store.quickCreationState() == loaded.state)
        try await store.close()
    }

    // Use the original 300 main-actor observations. During the parallel suite,
    // an unrelated synchronous encode may consume several seconds in a single turn.
    // This is a persistence check, not a latency assertion. Never flush on behalf
    // of the autosaver or treat a timeout as a successful correction.
    private func observeAutosave(_ stage: String, until ready: () -> Bool) async throws {
        let clock = ContinuousClock()
        let start = clock.now
        for tick in 0...300 {
            if ready() {
                print("AUTOSAVE", stage, "polls", tick, "elapsed", start.duration(to: clock.now))
                return
            }
            if tick < 300 { try await clock.sleep(for: .milliseconds(20)) }
        }
        Issue.record("Autosave did not reach \(stage) after 300 checks")
    }

    @Test func r5AutosaveCorrectionClearsOnlyItsOwnSizeFailure() async throws {
        let (store, quick, _) = try await fixture()
        let selected = try #require(quick.draft?.id)
        quick.setParameter("task", value: .text(String(repeating: "田", count: 5_600_000)), draftID: selected)
        try await observeAutosave("oversize") { quick.saveIssue != nil }
        try #require(quick.saveIssueCode == "project.failure.quickRecordSizeLimit")
        quick.setParameter("task", value: .text("fits"), draftID: selected)
        try await observeAutosave("corrected") { !quick.hasUnwrittenChanges }
        #expect(quick.saveIssue == nil && quick.errorCode == nil && quick.error == nil)
        #expect(!quick.hasUnwrittenChanges)
        let saved = try await store.quickCreationState()
        #expect(saved == quick.state)
        #expect(saved.drafts.first { $0.id == selected }?.node.parameters["task"] == .text("fits"))
        try await store.close()
    }

    @Test func r5CancelledAtArchiveBoundaryKeepsExistingDraft() async throws {
        let (store, quick, _) = try await fixture()
        let read = try await store.loadQuickCreationStateForWriting()
        let invocation = Task {
            try await store.saveQuickCreationState(QuickCreationState(), expectedRevision: read.token.revision,
                token: read.token, beforeRename: { withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { _ = try await invocation.value }
        #expect(try await store.quickCreationState() == read.state && quick.state == read.state)
        try await store.close()
    }

    @Test func r5SplitReceiptBelongsToOriginalOwner() async throws {
        let (store, quick, root, _) = try await threeLargeDrafts()
        let loaded = try await store.loadQuickCreationStateForWriting()
        let live = quick.state
        var reduced = live
        reduced.drafts = [try #require(quick.draft)]
        reduced.navigation = nil
        let proposal = reduced
        await #expect(throws: CancellationError.self) {
            _ = try await store.saveQuickCreationState(proposal, expectedRevision: loaded.token.revision,
                token: loaded.token, afterPublication: { throw CancellationError() })
        }
        let other = try await store.loadQuickCreationStateForWriting()
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.confirmDraftPublication(other.token)
        }
        let confirmed = try await store.confirmDraftPublication(loaded.token)
        #expect(confirmed.revision == loaded.token.revision + 1)
        #expect(try await store.quickCreationState() == other.state)
        await #expect(throws: (any Error).self) {
            _ = try await store.saveQuickCreationState(live, expectedRevision: confirmed.revision, token: confirmed)
        }
        var retry = live
        retry.revision = confirmed.revision
        let draft = try await store.draftArchive(retry.drafts[0], from: retry,
            at: root.appendingPathComponent("retry.dbackup"), token: confirmed)
        #expect(draft.removal != nil && quick.state == live)
        try await store.close()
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
        let removal = try #require(draft.removal)
        let archive = VerifiedQuickDraftArchive(destination: destination, plan: draft.plan,
                                                pointer: removal.pointer, id: result.id, seal: seal)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.commitDraftRemoval(removal.remaining, token: loaded.token, archives: [archive])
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

    private func threeLargeDrafts() async throws -> (ProjectStore, QuickGenerationController, URL, QuickCreationState) {
        let (store, quick, root) = try await fixture()
        let first = try #require(quick.draft)
        try quick.appendProjectDraft(first)
        try quick.appendProjectDraft(first)
        try await quick.flush()
        let disk = quick.state
        for (index, draft) in disk.drafts.enumerated() {
            let text = String(repeating: ["甲", "乙", "丙"][index], count: 2_800_000)
            quick.setParameter("task", value: .text(text), draftID: draft.id)
        }
        await #expect(throws: (any Error).self) { try await quick.flush() }
        try #require(quick.saveIssueCode == "project.failure.quickRecordSizeLimit")
        return (store, quick, root, disk)
    }

    @Test func r5ThreeLargeDraftsNeedTwoIndependentBackupsAndOneWrite() async throws {
        let (store, quick, root, disk) = try await threeLargeDrafts()
        let live = quick.state
        let first = root.appendingPathComponent("first.dbackup")
        let second = root.appendingPathComponent("second.dbackup")
        var confirmations = 0
        let result = try await quick.archiveDraft(live.drafts[2], to: first, nextDraft: { remaining in
            #expect(remaining == Array(live.drafts.prefix(2)))
            #expect(quick.state == live && quick.hasUnwrittenChanges)
            #expect((try? await store.quickCreationState()) == disk)
            #expect(FileManager.default.fileExists(atPath: first.path))
            return (live.drafts[0], second)
        }) {
            confirmations += 1
            #expect(quick.state == live)
            #expect((try? await store.quickCreationState()) == disk)
            #expect(FileManager.default.fileExists(atPath: second.path))
            return true
        }
        #expect(result == .removed && confirmations == 1)
        #expect(quick.state.revision == disk.revision + 1)
        #expect(quick.draft == live.drafts[1] && quick.state.drafts.count == 1)
        #expect(!quick.hasUnwrittenChanges && quick.saveIssue == nil)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.quickCreationState() == quick.state)
        try await reopened.close()
        for (backup, chosen) in [(first, live.drafts[2]), (second, live.drafts[0])] {
            let target = root.appendingPathComponent(UUID().uuidString + ".dproject")
            _ = try await ProjectStore.restoreBackup(at: backup, to: target)
            let restored = try await ProjectStore.open(at: target)
            let copy = controller(restored)
            await copy.load()
            #expect(copy.state.drafts == [chosen] && copy.draft == chosen)
            try await restored.close()
        }
    }

    @Test func r5PartialSplitAndTamperedFirstCopyNeverRemoveAnyDraft() async throws {
        let (store, quick, root, disk) = try await threeLargeDrafts()
        let live = quick.state
        let result = try await quick.archiveDraft(live.drafts[0], to: root.appendingPathComponent("keep.dbackup")) {
            Issue.record("The remainder does not fit")
            return true
        }
        #expect(result == .needsMoreSpace && quick.state == live)
        #expect(try await store.quickCreationState() == disk)
        let first = root.appendingPathComponent("first.dbackup")
        let second = root.appendingPathComponent("second.dbackup")
        await #expect(throws: (any Error).self) {
            try await quick.archiveDraft(live.drafts[0], to: first, nextDraft: { _ in
                (live.drafts[1], second)
            }) {
                do { try Data("{}".utf8).write(to: first.appendingPathComponent("quick-creation.json")) }
                catch { Issue.record("Could not modify fixture") }
                return true
            }
        }
        #expect(quick.state == live && quick.hasUnwrittenChanges && !quick.isImporting)
        #expect(try await store.quickCreationState() == disk)
        try await store.close()
    }

    @Test func r5SingleOversizedDraftRecoversExactFilesAndAttachmentThenAllowsEditing() async throws {
        let (store, quick, root) = try await fixture()
        let first = try #require(quick.draft)
        try quick.appendProjectDraft(first)
        try await quick.flush()
        let disk = quick.state
        let image = try PNGFixture.png()
        let ref = try await store.importWorkflowPNG(image, name: "Attached").record.reference
        let port = try #require(quick.definition?.inputs.first { $0.assetListKind == .image })
        quick.setInput(port.id, value: .data(.list(element: .asset(.image), items: [.init(value: .asset(ref))])),
                       draftID: first.id)
        let text = String(repeating: "原", count: 5_600_000) + "e\u{301}\r\n/"
        quick.setParameter("task", value: .text(text), draftID: first.id)
        quick.setFieldText("temperature", text: "0.", draftID: first.id)
        quick.setInput("content", value: .data(.text("输入\n")), draftID: first.id)
        await #expect(throws: (any Error).self) { try await quick.flush() }
        let live = quick.state
        let chosen = try #require(live.drafts.first)
        let backup = root.appendingPathComponent("files.dbackup")
        let result = try await quick.archiveDraft(chosen, to: backup) {
            Issue.record("A files-only rescue cannot authorize removal")
            return true
        }
        #expect(result == .filesOnly(backup))
        #expect(quick.state == live && quick.hasUnwrittenChanges)
        #expect(try await store.quickCreationState() == disk)
        let target = root.appendingPathComponent("files.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: target)
        let copy = try await ProjectStore.open(at: target)
        #expect(try await copy.quickCreationState().drafts.isEmpty)
        let raw = try Data(contentsOf: target.appendingPathComponent("Recovery/quick-draft.json"))
        let recovered = try JSONDecoder().decode(QuickDraft.self, from: raw)
        #expect(try recovered.matchesArchiveSelection(chosen))
        #expect(try Data(contentsOf: target.appendingPathComponent("Recovery/task.txt")) == Data(text.utf8))
        #expect(try Data(contentsOf: target.appendingPathComponent("Recovery/content.txt")) == Data("输入\n".utf8))
        let asset = try #require(await copy.snapshot().assets.first { $0.id == ref.assetID })
        let file = try await copy.assetURL(for: asset)
        #expect(try Data(contentsOf: file) == image)
        try await copy.close()

        try quick.editDraftAfterSizeFailure(chosen)
        #expect(quick.draft == chosen && quick.textPresentation == .single)
        quick.setParameter("task", value: .text("修改重试"), draftID: chosen.id)
        await quick.retrySave()
        #expect(quick.saveIssue == nil && !quick.hasUnwrittenChanges)
        #expect(quick.state.drafts.count == 2 && quick.draft?.inputs == chosen.inputs)
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.quickCreationState() == quick.state)
        try await reopened.close()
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
