import Foundation
import Testing
@testable import DWorkbench

@Suite("Accumulated project records", .serialized)
struct ProjectStorageBudgetTests {
    private func directory() throws -> URL {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("storage-budget-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test @MainActor func checkpointAndPublishedAssetFitTheAnnualProjection() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("sample.dproject"), name: "Fixture")
        let text = "午后的海边，逆光，远处一艘白色帆船"
        var node = try #require(WorkflowRegistry.standard.operation("d.text.input")).definition.makeNode()
        node.parameters["text"] = .text(text)
        let graph = WorkflowGraph(nodes: [node], layout: [.init(nodeID: node.id, x: 120, y: 120)])
        let plan = try WorkflowPlanCompiler().compile(graph, target: node.id)
        let executor = WorkflowPlanExecutor(executeCall: { context in
            let published = try await store.publishWorkflowAsset(data: Data(text.utf8), mediaType: "text/plain",
                name: "sample", operationID: "d.text.input", stepID: context.stepID)
            return .outputs(["output": .asset(published.record.reference)])
        }, save: { _ in })
        let checkpoint = try await executor.execute(.init(plan: plan))
        var run = WorkflowRun(id: checkpoint.runID, graph: graph, targetNodeID: node.id,
                              steps: checkpoint.records.map(\.step), status: .completed)
        run.planCheckpoint = checkpoint
        let revision = try #require(try await store.workflowState().archive?.revision)
        let saved = try await store.saveWorkflow(graphs: [graph], runs: [run], expectedRevision: revision)
        let manifest = await store.snapshot()
        let backup = try await store.backupPlan()
        let asset = try #require(manifest.assets.first)
        let record = try #require(saved.assets.first)
        #expect(backup.files.filter { $0.relativePath == asset.relativePath }.count == 1)
        #expect(backup.files.count == 3) // project, workflow, one text file
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let perRun = try encoder.encode(run).count + 1
        let perRecord = try encoder.encode(record).count + 1
        let perAsset = try encoder.encode(asset).count + 1
        let annual = 365 * 20
        #expect((perRun + perRecord) * annual < ProjectStorageBudget.workflowLimit(runs: annual, graphs: 1, assets: annual))
        #expect(perAsset * annual < ProjectStorageBudget.originalProjectBytes)
        print("B5 compact bytes including comma, run \(perRun), workflow asset \(perRecord), project asset \(perAsset)")
        try await store.close()
    }

    @Test func yearOfQuickRecordsSurvivesBackupAndStaleWrite() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("source.dproject"), name: "Quick")
        var node = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
        node.parameters["count"] = .integer(1)
        node.parameters["promptText"] = .text(String(repeating: "海边逆光", count: 32))
        let draft = QuickDraft(id: "image:fixture", node: node)
        var state = QuickCreationState()
        state.drafts = [draft]
        state.runs = (0..<(365 * 50)).map { _ in
            QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: .cancelled,
                           outputs: [:], candidates: [], issue: nil)
        }
        state.revision = try await store.saveQuickCreationState(state, expectedRevision: 0)
        let path = store.rootURL.appendingPathComponent("quick-creation.json")
        let original = try Data(contentsOf: path)
        try #require(original.count > 16 * 1_024 * 1_024)
        let backup = root.appendingPathComponent("year.dbackup")
        _ = try await store.createBackup(at: backup)
        let destination = root.appendingPathComponent("restored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination)
        let saved = try await restored.quickCreationState()
        #expect(saved == state)
        #expect(try Data(contentsOf: destination.appendingPathComponent("quick-creation.json")) == original)
        try await restored.close()

        // Same revision, different bytes. A long history grants no additional write authority.
        var edited = state
        edited.runs[0].issue = "external"
        let external = try edited.checkedPublication()
        try external.write(to: path, options: .atomic)
        await #expect(throws: ProjectStoreError.externalModification) {
            _ = try await store.saveQuickCreationState(state, expectedRevision: state.revision)
        }
        #expect(try Data(contentsOf: path) == external)
        try await store.close()
    }

    @Test func yearOfGraphsAndFrozenRunsReopensAndRejectsDuplicateIdentity() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("source.dproject")
        let store = try await ProjectStore.create(at: url, name: "Canvas")
        let revision = try #require(try await store.workflowState().archive?.revision)
        var node = try #require(WorkflowRegistry.standard.operation("d.text.input")).definition.makeNode()
        node.parameters["text"] = .text(String(repeating: "x", count: 4_300))
        let graphs = (0..<365).map { _ in WorkflowGraph(nodes: [node]) }
        // Historical runs without checkpoints remain readable alongside current graphs.
        let runs = (0..<(365 * 20)).map { index in
            WorkflowRun(graph: graphs[index / 20], targetNodeID: node.id, status: .completed)
        }
        let archive = try await store.saveWorkflow(graphs: graphs, runs: runs, expectedRevision: revision)
        let pointer = try #require(await store.snapshot().workflowSnapshot)
        try #require(pointer.byteCount > 32 * 1_024 * 1_024)
        try await store.close()
        let reopened = try await ProjectStore.open(at: url)
        let read = try #require(try await reopened.workflowState().archive)
        #expect(read == archive)
        await #expect(throws: WorkflowIssue.self) {
            _ = try await reopened.saveWorkflow(graphs: graphs, runs: runs + [runs[0]], expectedRevision: read.revision)
        }
        #expect(await reopened.snapshot().workflowSnapshot == pointer)
        try await reopened.close()
    }

    @Test func compactProjectWithManyAssetsStillChecksTheExactManifestBase() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("library.dproject")
        let store = try await ProjectStore.create(at: url, name: "Library")
        let revision = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [WorkflowGraph()], runs: [], expectedRevision: revision)
        var project = await store.snapshot()
        try await store.close()
        // Only project metadata is needed. No external authorizations or media reads.
        let note = String(repeating: "x", count: 1_700)
        project.assets = (0..<(365 * 50)).map { _ in
            let id = UUID()
            return ProjectAsset(id: id, relativePath: "WorkflowAssets/\(id.uuidString)/content.txt",
                                mediaType: "text/plain", role: .original, name: "fixture", note: note)
        }
        let bytes = try ProjectFiles.manifestData(project)
        try #require(bytes.count > 32 * 1_024 * 1_024)
        let file = url.appendingPathComponent(ProjectStore.manifestFilename)
        try bytes.write(to: file, options: .atomic)
        let opened = try await ProjectStore.open(at: url, expectedInstanceID: project.effectiveInstanceID)
        let last = try #require(project.assets.last)
        let saved = try await opened.updateAsset(id: last.id, name: "edited")
        #expect(saved.assets.first == project.assets.first)
        #expect(saved.assets.last?.name == "edited")
        try await opened.close()
        let reopened = try await ProjectStore.open(at: url)
        #expect(await reopened.snapshot() == saved)
        try await reopened.close()
    }

    @Test func sharedArchiveAcceptsOneFilePerResultAndStillRejectsDuplicateAssets() throws {
        let projectID = UUID()
        let digest = String(repeating: "a", count: 64)
        let records = (0..<(365 * (50 + 20 + 50))).map { _ in
            let ref = WorkflowAssetReference(projectID: projectID, assetID: UUID(), kind: .image, sha256: digest)
            return WorkflowAssetRecord(reference: ref, operationID: "d.asset.import")
        }
        var archive = WorkflowArchive(assets: records)
        try ProjectStore.validateWorkflowLimits(archive)
        archive.assets.append(records[0])
        #expect(throws: WorkflowIssue.self) { try ProjectStore.validateWorkflowLimits(archive) }
    }

    @Test func largeInputPreflightCountsStructureOutsideEscapedStrings() throws {
        let text = String(repeating: #"[,{"\"#, count: 1_500_000)
        let data = try JSONEncoder().encode([text, text])
        try #require(data.count > 16 * 1_024 * 1_024)
        #expect(ProjectStorageBudget.boundedStructure(data, originalLimit: 16 * 1_024 * 1_024))
        let dense = Data(("[" + String(repeating: "123,", count: 4_194_305) + "0]").utf8)
        #expect(!ProjectStorageBudget.boundedStructure(dense, originalLimit: 16 * 1_024 * 1_024))
    }

    @Test func expandedBytesRequireActualHistoryOnReadAndWrite() throws {
        var state = QuickCreationState()
        let node = try #require(WorkflowRegistry.standard.operation("d.image.generate")).definition.makeNode()
        var draft = QuickDraft(id: "fixture", node: node)
        draft.fieldText["promptText"] = String(repeating: "x", count: 16 * 1_024 * 1_024)
        state.drafts = [draft]
        #expect(throws: WorkflowIssue.self) { try state.checkedPublication() }
        let injected = try JSONEncoder().encode(state)
        #expect(throws: WorkflowIssue.self) { try ProjectStorageBudget.checkQuick(injected) }
        let graph = WorkflowGraph(name: String(repeating: "x", count: 32 * 1_024 * 1_024))
        let archive = WorkflowArchive(graphs: [graph])
        #expect(throws: WorkflowIssue.self) { try ProjectStore.workflowBytes(archive) }
        let bytes = try JSONEncoder().encode(archive)
        #expect(throws: ProjectStoreError.self) { try ProjectStorageBudget.checkWorkflow(bytes) }
    }
}
