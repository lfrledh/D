import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Inline melody and offline installation")
struct WorkflowScoreTests {
    @Test @MainActor func incompleteInlineScoreIsSavableButNotRunnable() throws {
        let route = try #require(DeclaredModel.routes.first { $0.acceptsScoreSources && $0.model.offered })
        let registry = WorkflowRegistry.standard
        let operation = try #require(registry.operation(route.id))
        var node = operation.definition.makeNode()
        let owner = UUID()
        #expect(registry.connectionIssue(for: node, present: [], owner: owner, tools: []) == nil)
        var grid = try #require(route.model.initialMelody)
        grid.draftLyrics = "风"
        #expect(try !MelodyTimeline(grid).canRun)
        node.parameters["notes"] = .text(String(decoding: try JSONEncoder().encode(grid), as: UTF8.self))
        let reopened = try JSONDecoder().decode(WorkflowNode.self, from: JSONEncoder().encode(node))
        #expect(reopened == node)
        let issue = registry.connectionIssue(for: reopened, present: [], owner: owner, tools: [])
        #expect(issue?.code == "melody.unreadable")
        #expect(issue?.nodeID == owner)
        let draft = QuickDraft(id: UUID().uuidString, node: reopened)
        #expect(QuickAudioPresentation.validationIssue(draft)?.code == "melody.unreadable")
        // Connected values replace draft parameters later, at invocation.
        for source in ["pitch", "lyrics"] {
            #expect(registry.connectionIssue(for: reopened, present: [source], owner: owner, tools: []) == nil)
        }
    }

    @Test @MainActor func scoreInputsStayLocalToInvocation() throws {
        let route = try #require(DeclaredModel.routes.first(where: { $0.acceptsScoreSources && $0.model.offered }))
        let definition = try #require(WorkflowRegistry.standard.operation(route.id)?.definition)
        #expect(definition.inputs.contains { $0.id == "lyrics" && $0.kinds.contains(.text) })
        #expect(definition.inputs.contains { $0.id == "pitch" && $0.kinds.contains(.record) })
        #expect(QuickAudioPresentation.isDeclaredMusic(route.id))
        let original = definition.makeNode()
        var working = original
        let notes = WorkflowNoteSequence(clock: .seconds, notes: [
            .init(id: "a", pitch: 60, start: 0, end: 0.75, velocity: 0.6),
            .init(id: "b", pitch: 62, start: 1, end: 1.5, velocity: 0.6)
        ], duration: 2)
        try DeclaredModel.applyScore(&working, melody: notes, lyrics: "风，雨")
        #expect(working.parameters["notes"] != original.parameters["notes"])
        let saved = try #require(working.parameters["notes"]?.string)
        let grid = try JSONDecoder().decode(MelodyGrid.self, from: Data(saved.utf8))
        #expect(grid.lyrics == "风雨")
        #expect(grid.rows.map(\.rest) == [false,true,false,true])
        #expect(grid.rows.compactMap { MelodyGrid.ticks($0.seconds) } == [750000,250000,500000,500000])
        let unchanged = working
        #expect(throws: DIssue.self) { try DeclaredModel.applyScore(&working, melody: notes, lyrics: "雨") }
        #expect(throws: DIssue.self) { try DeclaredModel.applyScore(&working, melody: notes, lyrics: "风-") }
        var withSilence = notes
        withSilence.notes.insert(.init(id: "s", pitch: 65, start: 0.75, end: 1, velocity: 0), at: 1)
        try DeclaredModel.applyScore(&working, melody: withSilence, lyrics: "风，雨")
        #expect(working == unchanged)
        var bad = notes
        bad.notes[0].end = 1.125
        #expect(throws: DIssue.self) { try DeclaredModel.applyScore(&working, melody: bad, lyrics: "风雨") }
        bad = notes
        bad.clock = .quarterNotes
        #expect(throws: DIssue.self) { try DeclaredModel.applyScore(&working, melody: bad, lyrics: "风雨") }
        #expect(working == unchanged)
    }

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
