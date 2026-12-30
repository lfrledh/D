import DFlux2Support
@testable import DAdapterKleinEngine
@testable import DAdapterVisionTextEngine
import AVFoundation
import CryptoKit
import CoreGraphics
import DInference
import DMLXBackend
import DRuntime
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

extension MLXHardwareTests {
    @Test(.timeLimit(.minutes(120)), .enabled(if: ProcessInfo.processInfo.environment["D_R4_QUEUE_OUTPUT"] != nil))
    func queuedReleaseAndThoughtTimings() async throws {
        let env = ProcessInfo.processInfo.environment
        let output = URL(fileURLWithPath: try #require(env["D_R4_QUEUE_OUTPUT"]))
        let q = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_VLM_DIR"]))
        let k = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_MODEL"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let trace = SwitchTiming()
        let text = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: output,
                                                            maximumPromptTokens: 262144, maximumOutputTokens: 262144),
                                        observer: { await trace.append($0) })
        let image = try MLXImageBackend(configuration: .init(artifactDirectory: output, profile: .scalableKlein4B),
                                        observer: { await trace.append($0) })
        let runtime = try InferenceRuntime(backends: [TimedRelease(base: text, trace: trace),
                                                      TimedRelease(base: image, trace: trace)],
                                           configuration: .init(memoryBudgetBytes: 12 << 30),
                                           decideLowMemory: { _ in .allowOnce })
        func question(_ i: Int, _ budget: Int?, layered: Bool = false) -> InferenceRequest {
            switchQuestion(q, i, budget, layered: layered)
        }
        let picture = InferenceRequest(model: .init(directory: k, revision: "ef52ee019fd1d0e75ae4deb40476ba65989716d7"),
            input: .image(.init(prompt: "雪地里的橘猫", width: 512, height: 512,
                               steps: 4, guidanceScale: 1, seed: 42,
                               executionProfile: ImageExecutionCapability.scalableKlein4B.profile, loadingStrategy: .staged)),
            loadingSelection: .automatic)
        let cases = [("stop", question(0, 64)), ("image", picture), ("text", question(0, nil)),
                     ("wrongRevision", InferenceRequest(model: .init(directory: q, revision: String(repeating: "0", count: 40)),
                          input: question(0, 64).input)), ("recovered", question(0, 64))]
        var started: [Double] = [], observed: [[String: Double]] = []
        var pending: InferenceRun?
        let owners = cases.map { label, request in
            ["case": label, "runID": request.id.uuidString,
             "backend": String(describing: label == "image" ? image.descriptor.id : text.descriptor.id)]
        }
        func saveQueue() async throws {
            let encoder = JSONEncoder()
            let intervals = await trace.intervals
            let events = await trace.lifecycle
            try encoder.encode(intervals).write(to: output.appendingPathComponent("queue-releases.json"), options: .atomic)
            try encoder.encode(events).write(to: output.appendingPathComponent("queue-lifecycle.json"), options: .atomic)
            try encoder.encode(observed).write(to: output.appendingPathComponent("queue.json"), options: .atomic)
        }
        do {
            try JSONEncoder().encode(owners).write(to: output.appendingPathComponent("queue-owners.json"), options: .withoutOverwriting)
            for (index, pair) in cases.enumerated() {
                let (label, request) = pair
                let run: InferenceRun
                if let queued = pending { run = queued; pending = nil }
                else {
                    try #require(index != 1 && index != 2, "Missed submission during the preceding execution")
                    started.append(ProcessInfo.processInfo.systemUptime)
                    run = try await runtime.submit(request, backendID: text.descriptor.id)
                }
                var facts: [String: Double] = ["submission": started[index]]
                var cancelled = false
                do {
                    for try await event in run.events {
                        let now = ProcessInfo.processInfo.systemUptime
                        if case .textPartial(_, let reason, let body) = event {
                            if !reason.isEmpty && facts["thought"] == nil { facts["thought"] = now }
                            if !body.isEmpty && facts["answer"] == nil { facts["answer"] = now }
                        }
                        if index < 2, pending == nil, (await trace.lifecycle).contains(where: {
                            $0.runID == request.id && $0.phase == (index == 0 ? .generating : .denoising)
                        }) {
                            let next = cases[index + 1].1
                            started.append(ProcessInfo.processInfo.systemUptime)
                            pending = try await runtime.submit(next, backendID: index == 0 ? image.descriptor.id : text.descriptor.id)
                            let snapshot = await runtime.snapshot()
                            #expect(snapshot.activeRunID == request.id && snapshot.queuedRunIDs.contains(next.id))
                            if index == 0 {
                                facts["stopRequested"] = ProcessInfo.processInfo.systemUptime
                                cancelled = true
                                await run.cancel()
                            }
                        }
                    }
                } catch where cancelled || label == "wrongRevision" {}
                let result = await run.outcome()
                facts["returned"] = ProcessInfo.processInfo.systemUptime
                switch result {
                case .completed(let value):
                    if label == "image" { #expect(!value.artifacts.isEmpty) }
                    else { #expect(value.textResponse?.finishReason == .stop) }
                    #expect(label != "wrongRevision" && label != "stop")
                case .failed(let reason):
                    #expect(label == "wrongRevision")
                    // An unknown revision does not qualify for calibrated resident loading.
                    guard case .memoryBudgetExceeded(let required, let limit) = reason else {
                        Issue.record("Uncalibrated revision failed for an unexpected reason")
                        break
                    }
                    facts["required"] = Double(required)
                    facts["limit"] = Double(limit)
                    #expect(required > limit && limit == 12 << 30)
                case .cancelled: #expect(label == "stop")
                }
                let intervals = await trace.intervals
                let events = await trace.lifecycle.filter { $0.runID == request.id }
                let matching = intervals.filter { $0.runID == request.id }
                let previous = observed.last(where: { $0["releaseEnd"] != nil })?["releaseEnd"]
                if let first = events.first {
                    facts["firstStage"] = first.uptimeSeconds
                    if let previous {
                        facts["sincePreviousRelease"] = first.uptimeSeconds - previous
                        #expect(first.uptimeSeconds >= previous)
                    }
                }
                // The next queued job may already have returned by the time this consumer resumes.
                // A wrong revision can be rejected before any backend execution.
                if label != "wrongRevision" { #expect(!events.isEmpty) }
                if label != "wrongRevision" || !events.isEmpty || !matching.isEmpty {
                    #expect(matching.count == 1)
                }
                if let release = matching.first {
                    #expect(release.backend == owners[index]["backend"])
                    #expect(release.start >= started[index] && release.end >= release.start)
                    if let previous { #expect(release.start >= previous) }
                    if let first = events.first {
                        #expect(first.uptimeSeconds <= release.start)
                        let drain = try #require(events.last(where: { $0.phase == .drained }))
                        let end = try #require(events.last)
                        #expect(end.phase == .released)
                        #expect(drain.uptimeSeconds <= release.start)
                        #expect(release.start <= end.uptimeSeconds && end.uptimeSeconds <= release.end)
                    }
                    facts["releaseStart"] = release.start
                    facts["releaseEnd"] = release.end
                    if index < 2 { #expect(started.count > index + 1 && started[index + 1] < release.start) }
                }
                observed.append(facts)
                try await saveQueue()
            }
            let intervals = await trace.intervals
            let assigned = intervals.compactMap(\.runID)
            #expect(assigned.count == Set(assigned).count)
            let order = cases.map { $0.1.id }.filter { assigned.contains($0) }
            #expect(assigned == order)
            let unowned = intervals.filter { $0.runID == nil }
            if let cleanup = unowned.first {
                // Only a standalone pre-execution rejection can have an unowned cleanup.
                let rejected = try #require(cases.firstIndex { $0.0 == "wrongRevision" })
                let returned = try #require(observed[rejected]["returned"])
                #expect(unowned.count == 1 && !assigned.contains(cases[rejected].1.id))
                #expect(cleanup.backend == owners[rejected]["backend"])
                #expect(cleanup.start >= started[rejected] && cleanup.end <= returned)
            }
        } catch {
            await runtime.shutdown()
            try await saveQueue()
            throw error
        }
        await runtime.shutdown()
    }

    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["D_R3_SWITCH_OUTPUT"] != nil))
    func qwenKleinSwitchTiming() async throws {
        let env = ProcessInfo.processInfo.environment
        let output = URL(fileURLWithPath: try #require(env["D_R3_SWITCH_OUTPUT"]))
        let q = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_VLM_DIR"]))
        let k = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_MODEL"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let trace = SwitchTiming()
        let text = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: output,
                                                            maximumPromptTokens: 262144, maximumOutputTokens: 262144),
                                        observer: { await trace.append($0) })
        let image = try MLXImageBackend(configuration: .init(artifactDirectory: output, profile: .scalableKlein4B),
                                        observer: { await trace.append($0) })
        let runtime = try InferenceRuntime(backends: [TimedRelease(base: text, trace: trace),
                                                      TimedRelease(base: image, trace: trace)],
                                           configuration: .init(memoryBudgetBytes: 12 << 30),
                                           decideLowMemory: { _ in .allowOnce })
        func question(_ i: Int, _ budget: Int?, layered: Bool = false) -> InferenceRequest {
            switchQuestion(q, i, budget, layered: layered)
        }
        let picture = InferenceRequest(model: .init(directory: k, revision: "ef52ee019fd1d0e75ae4deb40476ba65989716d7"),
            input: .image(.init(prompt: "雪地里的橘猫", width: 512, height: 512,
                               steps: 4, guidanceScale: 1, seed: 42,
                               executionProfile: ImageExecutionCapability.scalableKlein4B.profile, loadingStrategy: .staged)),
            loadingSelection: .automatic)
        var cases = [("cold", question(0, 0)), ("warm", question(0, 0)), ("image", picture),
                     ("cancel", question(0, 0)), ("after-cancel", question(0, nil)),
                     ("short", question(0, 64)), ("layered", question(0, 64, layered: true))]
        for index in 1...3 {
            cases += [("auto-\(index)", question(index, 0)), ("short-\(index)", question(index, 64)),
                      ("off-\(index)", question(index, nil))]
        }
        do {
            let encoder = JSONEncoder()
            for (index, (label, request)) in cases.enumerated() {
                let id = label == "image" ? image.descriptor.id : text.descriptor.id
                let run = try await runtime.submit(request, backendID: id)
                var body = "", cancelled = false
                do {
                    for try await event in run.events {
                        body += event.safeTextDelta ?? ""
                        if label == "cancel", !cancelled, (await trace.lifecycle).contains(where: {
                            $0.runID == request.id && $0.phase == .generating
                        }) {
                            cancelled = true
                            await run.cancel()
                        }
                    }
                } catch is CancellationError where cancelled {
                    // Stream cancellation is not proof of stopped work. Await the runtime below.
                }
                let result = await run.outcome()
                let intervals = await trace.intervals
                try #require(intervals.count == index + 1)
                let events = await trace.lifecycle.filter { $0.runID == request.id }
                let first = try #require(events.first)
                if index > 0 { #expect(first.uptimeSeconds >= intervals[index - 1].end) }
                let dir = output.appendingPathComponent(label)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                try encoder.encode(request).write(to: dir.appendingPathComponent("request.json"), options: .withoutOverwriting)
                try encoder.encode(events).write(to: dir.appendingPathComponent("events.json"), options: .withoutOverwriting)
                try encoder.encode(intervals[index]).write(to: dir.appendingPathComponent("release.json"), options: .withoutOverwriting)
                switch result {
                case .completed(let value):
                    try encoder.encode(value).write(to: dir.appendingPathComponent("result.json"), options: .withoutOverwriting)
                    #expect(label != "cancel")
                    if label == "image" {
                        #expect(!value.artifacts.isEmpty)
                    } else {
                        let response = try #require(value.textResponse)
                        #expect(response.finishReason == .stop)
                        #expect(!body.isEmpty && body == response.finalText)
                        if label == "layered" { #expect(value.metadata["loadingStrategy"] == "ssdLayered") }
                    }
                case .cancelled: #expect(label == "cancel" && cancelled)
                case .failed(let failure): throw failure
                }
            }
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }
}
