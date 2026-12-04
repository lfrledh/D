import DInference
@testable import DWorkbench
import Testing

@Suite("Music creation view", .serialized)
@MainActor
struct MusicCreationViewTests {
    @Test
    func musicProfileKeepsConditionRowsAndDoesNotPermitSourceOperations() {
        let row = MusicNoteDraft(pitchText: "not-yet-valid", startText: "-", durationText: "")
        let draft = AudioCreationDraft(prompt: "钢琴", operation: .generate, editRegion: nil,
                                       profile: .conditionedMusic,
                                       music: .init(notes: [row], hasNoteCondition: true))
        #expect(draft.music?.notes == [row])
        #expect(draft.operation == .generate)
        #expect(draft.editRegion == nil)
        #expect(throws: InferenceFailure.self) { try draft.makeRequest(source: nil) }
    }
}
