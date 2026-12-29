import DInference
import DMLXBackend
import Foundation
import Testing
import DAdapterSpeechEngine

struct SpeechRegistrationTests {
    @Test func declaredButUnavailableInProduct() async throws {
        let specs = try SignedEngineIndex.catalog.get().models.filter { $0.engine.id == SpeechEngine.engineID }
        let spec = try #require(specs.first)
        #expect(specs.count == 1 && !spec.offered)
        #expect(spec.files.count == 11 && spec.files.reduce(UInt64(0)) { $0 + $1.size } == 2_498_383_610)
        let root = FileManager.default.temporaryDirectory
        let adapter = try #require(SpeechEngine.install(.init(models: specs, artifacts: root, budget: 12 << 30,
            resources: nil, localConfiguration: nil, observer: { _ in })).first)
        #expect(adapter.models == specs)
        #expect(adapter.backend.descriptor.capabilities.isEmpty)
        #expect(throws: InferenceFailure.self) {
            try spec.invocation(for: .speech, inputs: ["text": [.text("Sample")]],
                                parameters: ["speaker": .text("other")], outputDirectory: root)
        }
        let frozen = try spec.invocation(for: .speech, inputs: ["text": [.text("Sample")]],
            parameters: ["speaker": .text("vivian")], outputDirectory: root)
        #expect(frozen.seed == 42 && frozen.parameters["speaker"] == .text("vivian"))
        let request = InferenceRequest(model: .init(directory: root, revision: spec.executionRevision,
            installationID: UUID()), input: .declared(frozen))
        try request.validate()
        await #expect(throws: InferenceFailure.inputIntegrityChanged("Frozen execution binding changed")) {
            try await adapter.backend.estimate(request)
        }
    }
}
