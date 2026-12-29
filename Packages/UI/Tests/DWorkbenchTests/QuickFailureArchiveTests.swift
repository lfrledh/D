import Foundation
import Testing
@testable import DWorkbench

extension QuickGenerationTests {
    @Test func failureMetadataRoundTripAndLegacyRecordRemainReadable() throws {
        let definition = try #require(WorkflowRegistry.standard.operation("d.model.language")?.definition)
        let draft = QuickDraft(id: "owned", node: definition.makeNode())
        var run = QuickRunRecord(id: UUID(), draft: draft, createdAt: Date(), status: .failed, outputs: [:], candidates: [], issue: nil)
        run.retainFailure(DIssue("raw诊断", code: "quick.failure.fieldNeedsInteger", arguments: ["field": "count"]))
        let bytes = try JSONEncoder().encode(run)
        #expect(try JSONDecoder().decode(QuickRunRecord.self, from: bytes) == run)
        var legacy = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        legacy.removeValue(forKey: "issueCode"); legacy.removeValue(forKey: "issueArguments")
        let restored = try JSONDecoder().decode(QuickRunRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(restored.id == run.id && restored.issue == "raw诊断" && restored.issueCode == nil)
        run.issue = "another raw failure"
        #expect(run.issueCode == nil && run.issueArguments == nil)
    }
}
