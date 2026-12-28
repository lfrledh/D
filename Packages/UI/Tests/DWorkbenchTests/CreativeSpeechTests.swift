#if DEBUG
import AVFoundation
@testable import DWorkbench
import Foundation
import Testing

@Suite(.serialized) @MainActor
struct CreativeSpeechTests {
    @Test func timedSegments() throws {
        let first = CMTimeRange(start: .zero, duration: CMTime(value: 162, timescale: 100))
        let second = CMTimeRange(start: first.end, duration: CMTime(value: 1386, timescale: 1000))
        let output = try CreativeSpeech.format([.init(text: "Orange.", time: first),
                                                .init(text: " 小船。", time: second)])
        #expect(output.text == "Orange. 小船。")
        #expect(output.subtitles == "1\n00:00:00,000 --> 00:00:01,620\nOrange.\n\n2\n00:00:01,620 --> 00:00:03,006\n小船。\n")
        #expect(throws: DIssue.self) { try CreativeSpeech.format([]) }
        #expect(throws: DIssue.self) { try CreativeSpeech.format([.init(text: "?", time: .invalid)]) }
        #expect(throws: DIssue.self) { try CreativeSpeech.format([.init(text: "A", time: second), .init(text: "B", time: first)]) }
    }
    @Test func aborted() async throws {
        let sample = Data([1])
        await #expect(throws: DIssue.self) { _ = try await CreativeSpeech.transcribe(sample, code: "en-US") }
        let job = Task { try await CreativeSpeech.transcribe(sample, code: "zh-CN") }
        job.cancel()
        await #expect(throws: CancellationError.self) { _ = try await job.value }
        var node = CreativeSpeech.operation.definition.makeNode()
        node.parameters["locale"] = .text("bad")
        #expect(throws: DIssue.self) { _ = try CreativeSpeech.language(node) }
    }

    // Use only locally authored speech, never the microphone or project recordings.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_CREATIVE_SPEECH"] != nil),
          arguments: ["en-US", "zh-CN"])
    func speech(_ code: String) async throws {
        let samples = try #require(ProcessInfo.processInfo.environment["D_TEST_CREATIVE_SPEECH"])
        let file = URL(fileURLWithPath: samples).appendingPathComponent("speech-\(code).wav")
        let store = try await CreativeWorkflowTests.makeStore()
        let input = try await store.importWorkflowMediaFile(at: file)
        let reg = WorkflowRegistry.standard
        var source = try #require(reg.operation("d.asset.reference")).definition.makeNode()
        source.assetReference = input.record.reference
        var node = try #require(reg.operation(CreativeSpeech.id)).definition.makeNode()
        node.parameters["locale"] = .text(code)
        var graph = WorkflowGraph(name: "Speech", nodes: [source, node])
        graph.connections = [.init(sourceNode: source.id, targetNode: node.id, targetPort: "input")]
        let rev = try #require(try await store.workflowState().archive?.revision)
        _ = try await store.saveWorkflow(graphs: [graph], runs: [], expectedRevision: rev)
        let c = CreativeWorkflowTests.controller(store)
        await c.load()
        await c.run(target: node.id, only: false)
        let run = try #require(c.runs.last)
        try #require(run.status == .completed)
        let values = try #require(run.steps.last?.outputs)
        guard case let .data(.text(body)) = values["output"], case let .data(.text(srt)) = values["subtitles"] else {
            Issue.record("Missing transcript or timeline")
            return
        }
        let keyword = code == "zh-CN" ? "小船" : "boat"
        #expect(body.contains(keyword) && srt.contains(keyword))
        #expect(!body.contains(" --> ") && srt.hasPrefix("1\n00:00:") && srt.contains(" --> 00:00:"))
        try await c.close()
        try await store.close()
        let cold = try await ProjectStore.open(at: store.rootURL)
        #expect(try await cold.workflowState().archive?.runs.last == run)
        try await cold.close()
    }
}
#endif
