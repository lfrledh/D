import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Stored text drafts and inference failures")
struct TextDraftArchiveTests {
    @Test func archiveRoundTripsExactDocumentIdentityAndUnicode() throws {
        let document = try TextDraftDocument(id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                                             revision: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
                                             text: "中文 e\u{301} 👩‍💻 🇯🇵")
        let data = try JSONEncoder().encode(document)
        #expect(try JSONDecoder().decode(TextDraftDocument.self, from: data) == document)
    }

    @Test func documentEnforcesTextLimit() throws {
        let oversizedText = String(repeating: "a", count: TextDraftDocument.maximumUTF8Bytes + 1)
        #expect(throws: TextDraftError.textTooLarge) { try TextDraftDocument(text: oversizedText) }
    }
}


extension TextDraftArchiveTests {
    @Test func inferenceFailurePreservesLegacyPayloadAndOptionalPresentation() throws {
        let legacy = Data(#"{"invalidRequest":{"_0":"original diagnostic"}}"#.utf8)
        #expect(try JSONDecoder().decode(InferenceFailure.self, from: legacy) == .invalidRequest("original diagnostic"))
        let current = InferenceFailure.invalidRequest("original diagnostic", presentationCode: "media.request.invalidRequest.test", arguments: ["limit": "128"])
        #expect(try JSONDecoder().decode(InferenceFailure.self, from: JSONEncoder().encode(current)) == current)
        #expect(current.localizedDescription == "original diagnostic")
    }
}
