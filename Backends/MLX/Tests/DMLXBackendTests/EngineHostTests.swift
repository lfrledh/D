import Darwin
import DInference
import Foundation
import Testing
@testable import DMLXBackend

@Suite(.serialized) struct EngineHostTests {
    @Test func inputRetirementRequiresOwnedFileAndDirectory() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        // Simulate the already opened private task directory used at cleanup.
        let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        func identity() throws -> AudioFileSystem.Identity {
            var info = stat()
            try #require(Darwin.fstatat(fd, "input.wav", &info, AT_SYMLINK_NOFOLLOW) == 0)
            return AudioFileSystem.Identity(info)
        }
        let input = folder.appendingPathComponent("input.wav")
        try Data([1]).write(to: input)
        let original = try identity()
        try Data([2,3]).write(to: input, options: .atomic)
        #expect(!SignedAudioProcess.removeInput(original, in: fd))
        #expect(try Data(contentsOf: input) == Data([2,3]))
        let new = try identity()
        #expect(!SignedAudioProcess.removeInput(new, in: -1))
        #expect(SignedAudioProcess.removeInput(new, in: fd))
        #expect(!fm.fileExists(atPath: input.path))
    }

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
            budget = value["memoryBudgetBytes"]
            if budget == 12:
                return {"artifacts": [], "metadata": {}}
            if budget == 13:
                emit({"progress":{"completed":2,"total":1}})
            if budget == 14:
                emit({"preview":{"_0":{"url":"file:///outside.png","mediaType":"image/png"}}})
            if budget == 18:
                from d_engine import EngineFault
                stopped = []
                signal.signal(signal.SIGTERM, lambda *_: stopped.append(True))
                for index in range(1024):
                    emit({"progress":{"completed":index,"total":1024}})
                    if stopped:
                        raise EngineFault("inputIntegrityChanged", "changed on backpressure")
                # The OS may buffer the last events before delivering TERM.
                deadline = time.monotonic() + 2
                while not stopped and time.monotonic() < deadline:
                    time.sleep(0.005)
                if stopped:
                    raise EngineFault("inputIntegrityChanged", "changed on backpressure")
                raise ValueError("overflow did not stop producer")
            if budget in (16, 17):
                if budget == 17:
                    open("release_error", "w").close()
                from d_engine import EngineFault
                def changed(*_):
                    raise EngineFault("inputIntegrityChanged", "frozen input changed")
                signal.signal(signal.SIGTERM, changed)
                emit({"stage":{"_0":"ready"}})
                time.sleep(30)
            if budget == 15:
                open("release_error", "w").close()
                emit({"stage":{"_0":"releasing"}})
                time.sleep(30)
            if value["memoryBudgetBytes"] == 10:
                raise ValueError("untrusted details")
            if value["memoryBudgetBytes"] == 11:
                emit({"stage":{"_0":"reject"}})
                time.sleep(30)
            emit({"stage":{"_0":"blocked" if signal.SIGTERM in signal.pthread_sigmask(signal.SIG_BLOCK, set()) else "running"}})
            if value["memoryBudgetBytes"] == 9:
                time.sleep(30)
            url = value["invocation"]["outputDirectory"].rstrip("/") + "/job/output.wav"
            return {"artifacts":[{"url":url,"mediaType":"audio/wav"}],"metadata":{"id":spec["id"]}}
        def release():
            with open("releases", "a") as file:
                file.write("x")
            if os.path.exists("release_error"):
                raise RuntimeError("cleanup failed")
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
        let permit = UUID()
        try await MLXExecutionLease.shared.acquire(permit)
        do {
            _ = try await engine.run(job(8), declaration: spec) { _ in }
            Issue.record("Parallel computation accepted")
        } catch let e as InferenceFailure { #expect(e == .executionBusy(preparingModel: false)) }
        do {
            _ = try await engine.prepare(prepare, declaration: spec) { _ in }
            Issue.record("Parallel preparation accepted")
        } catch let e as InferenceFailure { #expect(e == .executionBusy(preparingModel: false)) }
        await MLXExecutionLease.shared.relinquish(permit)
        for budget in 12...14 {
            do {
                _ = try await engine.run(job(UInt64(budget)), declaration: spec) { _ in }
                Issue.record("Invalid event/result accepted: \(budget)")
            } catch let e as InferenceFailure {
                guard case .backendFailed = e else { throw e }
            }
        }
        do {
            _ = try await engine.run(job(18), declaration: spec) { _ in try await Task.sleep(for: .seconds(3)) }
            Issue.record("Slow delivery hid an input change")
        } catch let e as InferenceFailure {
            #expect(e == .inputIntegrityChanged("changed on backpressure"))
        }
        for budget: UInt64 in [16, 17] {
            let changed = try job(budget)
            let (eventsBeforeCancel, report) = AsyncStream<InferenceOutput>.makeStream()
            let audit = Task {
                defer { report.finish() }
                return try await engine.run(changed, declaration: spec) { event in report.yield(event) }
            }
            var beforeCancel = eventsBeforeCancel.makeAsyncIterator()
            #expect(await beforeCancel.next() == .stage("ready"))
            audit.cancel()
            do {
                _ = try await audit.value
                Issue.record("Cancellation hid an input change")
            } catch let e as InferenceFailure {
                #expect(e == .inputIntegrityChanged("frozen input changed" + (budget == 17 ? "; engine release also failed" : "")))
            }
        }
        let badRelease = try job(15)
        let (stages, waiting) = AsyncStream<InferenceOutput>.makeStream()
        let task = Task {
            defer { waiting.finish() }
            return try await engine.run(badRelease, declaration: spec) { event in waiting.yield(event) }
        }
        var first = stages.makeAsyncIterator()
        #expect(await first.next() == .stage("releasing"))
        do {
            try await MLXExecutionLease.shared.acquire(permit)
            await MLXExecutionLease.shared.relinquish(permit)
            Issue.record("Host did not hold the shared permit")
        } catch let e as InferenceFailure { #expect(e == .executionBusy(preparingModel: false)) }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Missing release error")
        } catch let e as InferenceFailure {
            guard case .backendFailed = e else { throw e }
        } catch { Issue.record("Release error hidden: \(error)") }
    }
}
