import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Inline melody and offline installation")
struct WorkflowScoreTests {
    @Test func scoreInventoryAndSourceIntegrity() throws {
        let inventory = try ModelCatalog.entries()
        let row = try #require(inventory.first { $0.id == "qixuan-2.7.0-bigvgan" })
        let spec = try #require(row.availableDeclaration)
        let op = try #require(row.workflowProfileID)
        let route = try #require(DeclaredModel.route(op))
        #expect(!row.transferable)
        #expect(spec.localArchive == true)
        #expect(spec.allowsCommand && spec.offered)
        #expect(spec.files.contains { $0.path == "vocoder/bigvgan_generator.pt" })
        #expect(spec.files.contains { $0.path == "bank/dsdur/dsdict-zh.yaml" })
        try ModelLibrary.validateCatalog([row])
        let changed = ModelCatalogEntry(id: row.id, title: row.title, repository: row.repository,
            revision: String(repeating: "e", count: 64), files: row.files)
        #expect(throws: ModelLibraryError.self) { try ModelLibrary.validateCatalog([changed]) }
        #expect(!changed.transferable)
        let definition = try #require(WorkflowRegistry.standard.operation(op)?.definition)
        #expect(DeclaredFieldRules.editsMelody("notes", operation: op))
        #expect(!DeclaredFieldRules.editsMelody("lyrics", operation: op))
        let node = definition.makeNode()
        #expect(node.parameters["device"] == .text("CPU"))
        let raw = try #require(node.parameters["notes"]?.string)
        let grid = try JSONDecoder().decode(MelodyGrid.self, from: Data(raw.utf8))
        #expect(grid == spec.initialMelody)
        #expect(grid.lyrics == "啦-呀啦")
        #expect(grid.rows.compactMap { MelodyGrid.ticks($0.seconds) }.reduce(0,+) == 6_000_000)
        var changedNode = node
        changedNode.parameters["device"] = .text("MPS")
        #expect(try route.parameters(changedNode)["device"] == .text("MPS"))
        #expect(try JSONDecoder().decode(WorkflowNode.self, from: JSONEncoder().encode(changedNode)) == changedNode)
        #expect(node.parameters["notes"] == changedNode.parameters["notes"])
    }
}
