import DInference
import DTestSupport
import Foundation
import Testing
@testable import DWorkbench

private actor ProgressProbe: InferenceEngine {
    private var id: UUID?
    private var output: AsyncThrowingStream<InferenceOutput, Error>.Continuation?
    private var lowMemory = false
    private(set) var polls = 0

    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        let (events, continuation) = AsyncThrowingStream<InferenceOutput, Error>.makeStream()
        output = continuation
        id = request.id
        lowMemory = false
        continuation.yield(.videoPhase(.loading))
        return InferenceRun(id: request.id, events: events, cancel: { continuation.finish() }, outcome: { .cancelled })
    }

    func status() -> WorkbenchRuntimeStatus {
        polls += 1
        return .init(activeRunID: id, phase: "fixture", queuedRunIDs: [], state: .generating,
                     phaseCode: "running", lowMemoryMethod: lowMemory ? .layered : nil)
    }

    func enableLowMemory() { lowMemory = true }
    func emit(_ event: InferenceOutput) { output?.yield(event) }
}

@Suite("Request-scoped generation progress", .serialized, .timeLimit(.minutes(1)))
@MainActor struct GenerationProgressTests {
    private func wait(file: StaticString = #fileID, line: UInt = #line,
                      until ready: @MainActor () async -> Bool) async throws {
        try await waitForTestState(.seconds(5), poll: .milliseconds(20), file: file, line: line, until: ready)
    }

    @Test(arguments: ExternalVideoExecutionProfile.allCases)
    func quickAndServiceShareLiveEventsAcrossPollsAndAttempts(profile: ExternalVideoExecutionProfile) async throws {
        let root = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let path = URL(fileURLWithPath: root).appendingPathComponent("progress-" + UUID().uuidString + ".dproject")
        let store = try await ProjectStore.create(at: path, name: "Progress")
        let probe = ProgressProbe()
        let session = WorkbenchSession(engine: probe, backendID: profile.backendID,
            status: { await probe.status() }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let recipe = WorkflowVideoRecipe(profile: profile)
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: path, revision: profile.modelIdentity),
                  backendID: profile.backendID, videoRecipe: recipe)
        }
        let quick = QuickGenerationController(store: store) { service }
        do {
            await quick.load()
            try #require(quick.select(operationID: recipe.operationID, modelID: "video:" + profile.modelIdentity))
            let draft = try #require(quick.draft)
            quick.setParameter("promptText", value: .text("progress probe"), draftID: draft.id)
            try #require(quick.canStart)
            quick.start()
            let first = try #require(quick.activeRunID)
            try await wait { quick.progressPresentation?.code == "videoLoading" && quick.executionPhase == "running" }
            #expect(service.activity.current?.requestID == first)
            #expect(service.activity.current?.message == quick.progressPresentation)
            await probe.emit(.progress(completed: 3, total: 17))
            try await wait { quick.progressPresentation?.steps == "3/17" }
            quick.selectCategory(.image)
            #expect(quick.category == .image && quick.activeCategory == .video)
            await probe.enableLowMemory()
            try await wait { quick.progressPresentation?.code == "lowMemorySteps" }
            #expect(quick.executionSnapshot?.message?.steps == "3/17")
            await probe.emit(.progress(completed: 17, total: 17))
            try await wait { quick.executionSnapshot?.message?.steps == "17/17" }
            await probe.emit(.videoPhase(.decoding))
            try await wait { quick.progressPresentation?.code == "videoDecoding" }
            let polls = await probe.polls
            try await wait { await probe.polls >= polls + 2 }
            #expect(service.activity.current?.message == .init("videoDecoding"))
            #expect(quick.executionSnapshot?.message?.steps == nil)
            quick.selectCategory(.video)
            await probe.emit(.videoPhase(.writing))
            try await wait { quick.progressPresentation?.code == "videoWriting" }
            #expect(quick.requestStop(for: first))
            #expect(quick.progressPresentation?.code == "quick.cancelling")
            await quick.waitForCompletion()
            #expect(quick.activeCategory == nil && quick.executionSnapshot?.message == nil)

            try #require(quick.canStart)
            quick.start()
            let second = try #require(quick.activeRunID)
            #expect(second != first && quick.executionSnapshot == nil)
            try await wait { quick.executionSnapshot?.message?.code == "videoLoading" }
            #expect(quick.executionSnapshot?.requestID == second)
            #expect(!quick.requestStop(for: first))
            await probe.emit(.progress(completed: 1, total: 9))
            try await wait { quick.executionSnapshot?.message?.steps == "1/9" }
            await quick.cancel()
            #expect(!quick.isRunning && quick.executionSnapshot?.message == nil)
            try await quick.prepareForTermination()
        } catch {
            print("progress fixture failed", profile, error, "polls", await probe.polls,
                  "phase", quick.executionPhase ?? "-", "message", quick.progressPresentation?.code ?? "-")
            await quick.cancel()
            try? await store.close()
            throw error
        }
        try await store.close()
    }

    @Test func videoTransitionsAreDeliveredInOrderEvenWithinOneDisplayInterval() async {
        let stream = AsyncThrowingStream<InferenceOutput, Error> { output in
            output.yield(.videoPhase(.loading))
            output.yield(.progress(completed: 1, total: 1))
            output.yield(.videoPhase(.decoding))
            output.yield(.videoPhase(.writing))
            output.finish()
        }
        let collector = WorkflowEventCollector(maximumBytes: 16)
        let run = InferenceRun(id: UUID(), events: stream, cancel: {}, outcome: { .cancelled })
        var codes = [String]()
        let error = await collector.consume(run) { codes.append($0.code) }
        #expect(error == nil)
        #expect(codes == ["videoLoading", "steps", "videoDecoding", "videoWriting"])
        #expect(await collector.snapshot().progress == nil)
    }

    @Test func candidateProgressIsOrderedAndNeverBecomesTextOrVideo() async {
        let stream = AsyncThrowingStream<InferenceOutput, Error> { out in
            out.yield(.progress(completed: 0, total: 2))
            out.yield(.videoPhase(.writing))
            out.yield(.textDelta("not a caption"))
            out.yield(.progress(completed: 3, total: 2))
            out.yield(.progress(completed: 2, total: 2))
            out.finish()
        }
        let run = InferenceRun(id: UUID(), events: stream, cancel: {}, outcome: { .cancelled })
        let collector = WorkflowEventCollector(maximumBytes: 1)
        var events: [WorkflowProgressMessage] = []
        let error = await collector.consume(run, candidate: (2, 3)) { events.append($0) }
        #expect(error == nil)
        #expect(events.map(\.steps) == ["0/2", "2/2"])
        #expect(events.allSatisfy { $0.code == "candidateProgress" && $0.arguments["index"] == "2" && $0.arguments["count"] == "3" })
        let final = await collector.snapshot()
        #expect(final.text.isEmpty && final.progress == nil)
    }

    @Test func resetsSameIDAndRejectsInvalidStepsAndForeignPhases() async throws {
        let id = UUID()
        let stream = AsyncThrowingStream<InferenceOutput, Error> { output in
            output.yield(.progress(completed: 0, total: 24))
            output.yield(.videoPhase(.writing))
            output.yield(.progress(completed: 25, total: 24))
            output.yield(.progress(completed: -1, total: 24))
            output.yield(.progress(completed: 0, total: 0))
            output.finish()
        }
        let collector = WorkflowEventCollector(maximumBytes: 16)
        let run = InferenceRun(id: id, events: stream, cancel: {}, outcome: { .cancelled })
        #expect(await collector.consume(run) == nil)
        let progress = await collector.snapshot().progress
        #expect(progress?.steps == "0/24")
        let activity = WorkflowCallActivityState()
        activity.begin(.init(node: .init(operationID: "d.image.generate", title: "Image"), stepID: UUID(), inputs: [:]))
        activity.beginRequest(id)
        activity.update(phase: "running", progress: "", message: progress)
        activity.beginRequest(id)
        #expect(activity.current?.message == nil && activity.current?.phase == "preparing")
        let status = WorkbenchRuntimeStatus(activeRunID: id, phase: nil, queuedRunIDs: [], state: .releasing,
                                            phaseCode: "running", lowMemoryMethod: .layered)
        #expect(status.phaseCode(for: id) == "releasing")
    }
}
