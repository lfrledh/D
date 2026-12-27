import DInference
import Foundation
import Testing
@testable import DMLXBackend

@Suite(.serialized) struct EngineHostTests {
    @Test func isolatedFileProtocol() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let implementation = folder.appendingPathComponent("engine.py")
        let host = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Engines/_host/host.py")
        let code = """
        import os, signal, time
        def inspect(spec, value, emit):
            print("A native dependency may write to stdout")
            return {"seal":"ready","retainedBytes":5,"requiredFreeBytes":0,"needsCopy":False}
        def estimate(spec, value, emit):
            return [{"resources":{"peakBytes":8,"confidence":"estimated"},"version":1}]
        def prepare(spec, value, emit):
            assert value["resume"] == "checkpoint"
            emit({"progress":{"completed":1,"total":1}})
            return inspect(spec, value, emit)
        def run(spec, value, emit):
            if value["memoryBudgetBytes"] == 10:
                raise ValueError("untrusted details")
            if value["memoryBudgetBytes"] == 11:
                emit({"stage":{"_0":"reject"}})
                time.sleep(30)
            emit({"stage":{"_0":"blocked" if signal.SIGTERM in signal.pthread_sigmask(signal.SIG_BLOCK, set()) else "running"}})
            if value["memoryBudgetBytes"] == 9:
                time.sleep(30)
            return {"artifacts":[],"metadata":{"id":spec["id"]}}
        def release():
            with open("releases", "a") as file:
                file.write("x")
        """
        try Data(code.utf8).write(to: implementation)
        let engine = try SubprocessModelEngine(interpreter: URL(fileURLWithPath: "/usr/bin/python3"),
                                              host: host, implementation: implementation, workspace: folder,
                                              environment: [:], timeout: 10)
        let id = UUID().uuidString
        let rev = String(repeating: "b", count: 40)
        let raw = """
        {"id":"\(id)","repository":"test","revision":"\(rev)",
        "files":[{"path":"item","sha256":"\(String(repeating: "1", count: 64))","size":5}],
        "display":{"family":"Probe","name":"Probe","precision":"test","purposeKey":"purpose"},
        "engine":{"id":"test","minVersion":1,"config":{}},
        "tasks":[{"task":"speech.generate","inputs":{"text":{"required":true}},
        "output":{"audio":true},"parameters":[]}],"memory":{"fixed":8},"residency":["full"],
        "preparation":[{"engine":"test","converter":"assemble","version":1}],
        "offered":true,"verification":["fixture"]}
        """
        let spec = try JSONDecoder().decode(EngineDeclaration.self, from: Data(raw.utf8))
        try spec.validate(engines: ["test": 1], keys: ["purpose"])
        let file = ModelReference(directory: folder, revision: rev, installationID: UUID())
        let probe = try await engine.inspect(file, residency: .full, declaration: spec)
        #expect(probe.seal == "ready")
        let input = try spec.invocation(for: .speech, inputs: ["text": [.text("Hello 试验")]],
                                        parameters: [:], outputDirectory: folder)
        func job(_ budget: UInt64) throws -> EngineJob {
            try .init(request: .init(model: file, input: .declared(input), memoryBudgetBytes: budget),
                      declaration: spec, seal: probe.seal)
        }
        let estimates = try await engine.estimate(job(8), declaration: spec)
        #expect(estimates.first?.resources.peakBytes == 8)
        let prepare = EnginePreparation(source: file, seal: probe.seal, step: spec.preparation[0],
                                        staging: folder, resume: "checkpoint")
        let (events, sink) = AsyncStream<InferenceOutput>.makeStream()
        let prepared = try await engine.prepare(prepare, declaration: spec) { event in sink.yield(event) }
        #expect(prepared == probe)
        let done = try await engine.run(job(8), declaration: spec) { event in sink.yield(event) }
        #expect(done.metadata["id"] == id)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .progress(completed: 1, total: 1))
        #expect(await iterator.next() == .stage("running"))
        let slow = try job(9)
        let active = Task {
            defer { sink.finish() }
            return try await engine.run(slow, declaration: spec) { event in sink.yield(event) }
        }
        #expect(await iterator.next() == .stage("running"))
        active.cancel()
        await #expect(throws: CancellationError.self) { try await active.value }
        sink.finish()
        do {
            _ = try await engine.run(job(10), declaration: spec) { _ in }
            Issue.record("Missing failure")
        } catch let problem as InferenceFailure {
            #expect(problem == .backendFailed("ValueError"))
        }
        do {
            _ = try await engine.run(job(11), declaration: spec) { _ in throw InferenceFailure.consumerTooSlow }
            Issue.record("Missing callback failure")
        } catch let problem as InferenceFailure {
            #expect(problem == .consumerTooSlow)
        }
        let count = try String(contentsOf: folder.appendingPathComponent("releases"), encoding: .utf8)
        #expect(count == "xxxxxxx")
    }
}
