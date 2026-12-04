import DWorkbench
import Testing
@testable import UI

@Suite("Audio workbench view", .serialized)
@MainActor
struct AudioWorkbenchViewTests {
    @Test
    func actionValuePreservesUnicodeAndImmutableRangeInput() {
        var suppliedName = ""
        var suppliedRange: AudioFrameRange?
        let callbacks = AudioWorkbenchActions(
            importOriginal: {},
            startRecording: {},
            finishRecording: {},
            saveNote: { _, _ in },
            selectClip: { _ in },
            addClip: { range, name in
                suppliedRange = range
                suppliedName = name
            },
            exportOriginal: {},
            exportRange: { _ in }
        )
        let unicode = "片段 e\u{301} 👩‍💻"
        let original = AudioFrameRange(startFrame: 1, endFrame: 2)
        callbacks.addClip(original, unicode)

        #expect(suppliedName.utf8.elementsEqual(unicode.utf8))
        #expect(suppliedRange == original)
    }
}
