import DInference
import DRuntime
import Foundation
import Testing
@testable import DWorkbench

@MainActor
struct VideoProjectSessionTests {
    @Test func workflowVideoHasOnePreviewOwnerAndClosesWithProject() async throws {
        let root = try VideoProjectFixture.root()
        let file = root.appendingPathComponent("test.mp4")
        let project = root.appendingPathComponent("Preview.dproject")
        let input = try VideoProjectFixture.draft().makeRequest()
        try await VideoProjectFixture.write(file, input: input)
        let original = try Data(contentsOf: file)
        let store = try await ProjectStore.create(at: project, name: "Preview")
        let item = try await store.publishWorkflowVideo(data: original, expected: input, name: "Preview",
            operationID: "d.video.generate", request: .init(model: .init(directory: root), input: .video(input)))
        let reference = item.record.reference
        try await store.close()

        let suite = "D.VideoSessionCPU.\(UUID())"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let owner = ProjectSession(sessionFactory: { _ in
            WorkbenchSession(engine: PreviewOnlyEngine(), backendID: "fixture",
                status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) },
                shutdown: {}, cleanup: {}, validateModel: { _ in })
        }, settings: settings)
        await owner.openProject(at: project)
        await owner.openWorkflow()
        let controller = try #require(owner.workflow)
        let first = UUID(), second = UUID()
        #expect(await owner.prepareWorkflowPreview(reference, controller: controller, requestID: first) != nil)
        let previous = owner.videoPreviewIdentity
        #expect(await owner.prepareWorkflowPreview(reference, controller: controller, requestID: second) != nil)
        let current = owner.videoPreviewIdentity
        #expect(previous != current)
        owner.endWorkflowPreview(reference, requestID: first)
        #expect(owner.videoPreviewIdentity == current)
        let url = try #require(owner.videoPreviewURL)
        #expect(try Data(contentsOf: url) == original)
        owner.endWorkflowPreview(reference, requestID: second)
        #expect(owner.videoPreviewURL == nil)
        #expect(await owner.prepareWorkflowPreview(reference, controller: controller, requestID: UUID()) != nil)
        #expect(await owner.requestClose())
        #expect(owner.videoPreviewURL == nil)
    }

    private actor PreviewOnlyEngine: InferenceEngine {
        func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
            Issue.record("Preview must not start generation")
            throw CancellationError()
        }
    }
}
