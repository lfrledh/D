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
@Suite("Fixed Qwen VLM real GPU responses", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["D_TEST_QWEN_VLM_DIR"] != nil))
struct QwenVLMRealTests {
    private actor Trace {
        var events: [MLXLifecycleEvent] = []
        func append(_ value: MLXLifecycleEvent) { events.append(value) }
        func forRun(_ id: UUID) -> [MLXLifecycleEvent] { events.filter { $0.runID == id } }
    }
    /// One saved first-turn configuration. Run only with an explicitly supplied QA image.
    @Test(.timeLimit(.minutes(60)),
          .enabled(if: ProcessInfo.processInfo.environment["D_TEST_QWEN_TRIAL_IMAGE"] != nil))
    func automaticImageAfterPreparation() async throws {
        let env = ProcessInfo.processInfo.environment
        let image = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_TRIAL_IMAGE"]))
        let bytes = try Data(contentsOf: image)
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let frame = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let asset = TextImageReference(url: image, width: frame.width, height: frame.height,
            byteCount: UInt64(bytes.count), contentSHA256: digest)
        let root = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]))
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let model = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_VLM_DIR"]))
        let backend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: root))
        let runtime = try InferenceRuntime(backends: [backend],
            configuration: try RuntimeConfiguration(memoryBudgetBytes: 12 << 30),
            decideLowMemory: { proposal in
                #expect(proposal.preferredEstimate.peakBytes > proposal.budget)
                #expect(proposal.estimate.peakBytes <= proposal.budget)
                return .allowOnce
            })
        let input = TextRequest(prompt: "", maxTokens: 4096, temperature: 1, topP: 0.95,
            execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 8192),
            visualProcessing: .init(maximumVideoFrames: 64),
            messages: [.init(role: .user, parts: [.image(asset), .text("这张图里有什么？一句话回答。")])],
            thinking: .init(thinkingBudgetTokens: 0), seed: 6_769_813_561_541_011_228,
            loadingStrategy: .resident, topK: 20, minP: 0, presencePenalty: 1.5, repetitionPenalty: 1)
        let request = InferenceRequest(model: .init(directory: model, revision: "8b2b98c00a6b4d291155e4890773ca8f769aee53"),
            input: .text(input), loadingSelection: .automatic)
        let run = try await runtime.submit(request, backendID: backend.descriptor.id)
        var body = ""
        for try await event in run.events { body += event.safeTextDelta ?? "" }
        let outcome = await run.outcome()
        let record = await run.executionRecord()
        await runtime.shutdown()
        #expect(record?.method == .layered)
        #expect(record?.decision == .allowOnce)
        guard case .completed(let result) = outcome else { Issue.record("Visual response did not complete"); return }
        let response = try #require(result.textResponse)
        #expect(response.finishReason == .stop)
        #expect(!body.isEmpty && body == response.finalText)
        print("D_IMAGE_TRIAL", digest, frame.width, frame.height, response.finishReason, body.utf8.count)
        try JSONEncoder().encode(response).write(to: root.appendingPathComponent("response.json"), options: .withoutOverwriting)
    }

    /// R3 synthetic image, three frozen questions and seeds. Only accepted answers become history.
    @Test(.timeLimit(.minutes(240)), .enabled(if: ProcessInfo.processInfo.environment["D_R4_OUTPUT"] != nil))
    func imageConversationBoundaries() async throws {
        let env = ProcessInfo.processInfo.environment
        let image = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_TRIAL_IMAGE"]))
        let bytes = try Data(contentsOf: image)
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let frame = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let asset = TextImageReference(url: image, width: frame.width, height: frame.height,
            byteCount: UInt64(bytes.count), contentSHA256: digest)
        let root = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]))
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let model = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_VLM_DIR"]))
        let folder = URL(fileURLWithPath: try #require(env["D_R4_OUTPUT"]))
        let prompts = [
            "Describe the main subject of this image in five words. Our project code is OAK75. Do not include that code in your answer.",
            "What project code did I give with the picture? Reply with just the code.",
            "Write our project code again, in lowercase only."
        ]
        let seeds: [UInt64] = [8333836633709192148, 13817985885832908094, 15202681571708285319]
        var records = [[String: String]]()
        let mode = env["D_R4_REPLAY_HISTORY"] == nil ? "image-turns" : "replay-third"
        let series = folder.appendingPathComponent(mode + "-" + UUID().uuidString)
        let recordURL = series.appendingPathExtension("json")
        try FileManager.default.createDirectory(at: series, withIntermediateDirectories: false)
        // Recheck just the failing transition after a parser change, without
        // regenerating the two long prefixes. Accept only the synthetic input
        // pinned to this experiment. Never log the conversations themselves.
        var prefix = [TextMessage]()
        if let path = env["D_R4_REPLAY_HISTORY"] {
            struct Part: Decodable { let text: String? }
            struct Message: Decodable { let role: String; let parts: [Part]; let reasoningContent: String? }
            let input = try Data(contentsOf: URL(fileURLWithPath: path))
            let hash = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
            guard hash == "3ace43c44e64d95f7f83af6b045588f8e96b5dd271748009004ff16b2b5fd6f5",
                  digest == "ca9e25339e022b5b9d7148a626ad9c5dafb9ee4aa3e1f678626f27651b37288c"
            else { throw InferenceFailure.backendFailed("Wrong QA history or image") }
            let history = try JSONDecoder().decode([Message].self, from: input)
            for i in 0..<2 {
                prefix.append(.init(role: .user, parts: i == 0 ? [.image(asset), .text(prompts[0])] : [.text(prompts[1])]))
                let saved = history[i * 2 + 1]
                let body = try #require(saved.parts.first?.text)
                prefix.append(.init(role: .assistant, parts: [.text(body)], reasoningContent: saved.reasoningContent))
            }
        }
        let trace = SwitchTiming()
        let backend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: root),
                                            observer: { await trace.append($0) })
        let runtime = try InferenceRuntime(backends: [TimedRelease(base: backend, trace: trace)],
            configuration: try RuntimeConfiguration(memoryBudgetBytes: 12 << 30))
        for strategy in [TextLoadingStrategy.ssdLayered, .resident] {
            var messages = prefix
            for turn in (prefix.count / 2)...2 {
                var parts: [TextMessagePart] = [.text(prompts[turn])]
                if turn == 0 { parts.insert(.image(asset), at: 0) }
                messages.append(.init(role: .user, parts: parts))
                var accepted: TextMessage?
                let budgets: [Int?] = !prefix.isEmpty ? [64] : turn == 2 ? [64, 0, nil] : [turn == 0 ? 0 : 64]
                for budget in budgets {
                    let input = TextRequest(prompt: "", maxTokens: 4096, temperature: 1, topP: 0.95,
                        execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 8192),
                        visualProcessing: .init(maximumVideoFrames: 64), messages: messages,
                        thinking: .init(enableThinking: budget == nil ? false : nil, thinkingBudgetTokens: budget),
                        seed: seeds[turn], loadingStrategy: strategy,
                        topK: 20, minP: 0, presencePenalty: 1.5, repetitionPenalty: 1)
                    let request = InferenceRequest(model: .init(directory: model,
                        revision: "8b2b98c00a6b4d291155e4890773ca8f769aee53"), input: .text(input))
                    let key = budget.map(String.init) ?? "off"
                    let dir = series.appendingPathComponent("\(strategy.rawValue)-turn-\(turn + 1)-\(key)")
                    var sample = QwenSample()
                    sample.facts = ["turn": String(turn + 1), "budget": key, "seed": String(seeds[turn]),
                                    "route": strategy.rawValue, "image": digest, "series": mode,
                                    "historyTurns": String(turn), "replayedTurns": String(prefix.count / 2)]
                    await sample.measure(request, backend: backend, runtime: runtime, trace: trace)
                    if let answer = sample.result?.textResponse {
                        let text = answer.finalText ?? ""
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let rawHash = SHA256.hash(data: Data(answer.rawText.utf8)).map { String(format: "%02x", $0) }.joined()
                        sample.facts["rawSHA256"] = rawHash
                        sample.facts["bodySHA256"] = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
                        sample.facts["codeOccurrences"] = String(text.lowercased().components(separatedBy: "oak75").count - 1)
                        if !prefix.isEmpty, strategy == .ssdLayered {
                            sample.facts["sameSavedRawBytes"] = String(rawHash == "1d37d7a4ab4c27e8a76c5f33f557bcf48ba4a2b5832563d74f08d61723ad4ecd")
                        }
                        if turn == 1 { sample.facts["uppercaseExact"] = String(trimmed == "OAK75") }
                        if turn == 2 { sample.facts["lowercaseExact"] = String(trimmed == "oak75") }
                        if sample.accepted {
                            accepted = .init(role: .assistant, parts: [.text(text)], reasoningContent: answer.reasoningText)
                        }
                    }
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                        try sample.write(to: dir)
                        var values = sample.facts.merging(sample.counts) { original, _ in original }
                        values["evidence"] = dir.lastPathComponent
                        records.append(values)
                        try JSONEncoder().encode(records).write(to: recordURL, options: .atomic)
                        try #require(sample.idle, "Runtime not idle")
                    } catch {
                        await runtime.shutdown()
                        throw error
                    }
                    if sample.facts["finish"] == "stop", !sample.accepted {
                        Issue.record("Stopped response lacked a safe matching body or verified release")
                    }
                }
                guard let accepted else { break }
                messages.append(accepted)
            }
        }
        await runtime.shutdown()
        for route in ["ssdLayered", "resident"] {
            let runs = records.filter { $0["route"] == route }
            if let refusal = runs.first(where: { $0["failureCase"] == "memoryBudgetExceeded" }) {
                #expect(route == "resident" && refusal["required"] != nil && refusal["limit"] != nil)
                continue  // This route has no three-turn acceptance result.
            }
            #expect(runs.count == (prefix.isEmpty ? 5 : 1))
            for run in runs {
                #expect(run["accepted"] == "true")
                if run["turn"] == "1" { #expect(run["codeOccurrences"] == "0") }
                if run["turn"] == "2" { #expect(run["uppercaseExact"] == "true") }
                if run["turn"] == "3" { #expect(run["lowercaseExact"] == "true") }
            }
        }
        let third = try #require(records.first {
            $0["turn"] == "3" && $0["route"] == "ssdLayered" && $0["budget"] == "64"
        })
        #expect(third["finish"] == "stop" && third["lowercaseExact"] == "true")
    }

    /// A separate entry avoids regenerating the already-validated text, image and
    /// tool samples when only timestamped, multi-frame video coverage is missing.
    @Test(.timeLimit(.minutes(120)),
          .enabled(if: ProcessInfo.processInfo.environment["D_TEST_QWEN_MULTIFRAME_FILE"] != nil))
    func timestampedMultiFrameVideoThroughRuntime() async throws {
        let env = ProcessInfo.processInfo.environment
        let model = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_VLM_DIR"]))
        let revision = try #require(env["D_TEST_QWEN_REVISION"])
        let video = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_MULTIFRAME_FILE"]))
        let bytes = try Data(contentsOf: video)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let duration = try await AVURLAsset(url: video).load(.duration).seconds
        try #require(duration >= 2 && duration <= 4, "Use the short multi-frame fixture, not a one-frame smoke clip")
        let root = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("qwen-video-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let artifacts = root.appendingPathComponent("artifacts")
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: false)
        let trace = Trace(), encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let backend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: artifacts,
            maximumPromptTokens: 4096, maximumOutputTokens: 128), observer: { await trace.append($0) })
        let runtime = try InferenceRuntime(backends: [backend], configuration: try .init(memoryBudgetBytes: 15 * 1024 * 1024 * 1024))
        let input = TextRequest(prompt: "Describe the changes you see over time in this short video. Be concise.",
            maxTokens: 128, temperature: 0,
            execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 4096),
            video: .init(url: video, byteCount: UInt64(bytes.count), contentSHA256: digest, durationSeconds: duration),
            thinking: .init(enableThinking: false), seed: 42, loadingStrategy: .ssdLayered)
        let request = InferenceRequest(model: .init(directory: model, revision: revision), input: .text(input))
        try encoder.encode(request).write(to: root.appendingPathComponent("request.json"), options: .withoutOverwriting)
        let start = Date()
        do {
            let run = try await runtime.submit(request, backendID: backend.descriptor.id)
            var streamed = ""
            for try await event in run.events { if let value = event.safeTextDelta { streamed += value } }
            guard case .completed(let result) = await run.outcome() else { throw InferenceFailure.backendFailed("Multi-frame run did not complete") }
            let text = try #require(result.textResponse?.finalText)
            #expect(!text.isEmpty && text == streamed && result.textResponse?.finishReason == .stop)
            let requested = try #require(result.metadata["videoRequestedTimestamps"]?.split(separator: ",").compactMap { Double($0) })
            let actual = try #require(result.metadata["videoActualTimestamps"]?.split(separator: ",").compactMap { Double($0) })
            let expected = (0..<Int(ceil(duration * 2))).map { Double($0) / 2 }.filter { $0 < duration }
            #expect(requested == expected && actual.count == expected.count && expected.count >= 4)
            #expect(zip(actual, expected).allSatisfy { abs($0 - $1) <= 0.001 })
            #expect(Set(actual).count == actual.count)
            #expect(result.metadata["videoDecodedFrames"] == String(expected.count))
            #expect(result.metadata["videoSourceSHA256"] == digest && result.metadata["modelRevision"] == revision)
            #expect((Int(result.metadata["visualTokens"] ?? "") ?? 0) > 0)
            let lifecycle = await trace.forRun(request.id), state = await runtime.snapshot()
            #expect(state.activeRunID == nil && state.reservedBytes == 0)
            #expect(lifecycle.last?.phase == .released)
            #expect(lifecycle.last?.memory.activeBytes == 0 && lifecycle.last?.memory.cacheBytes == 0)
            #expect(SHA256.hash(data: try Data(contentsOf: video)).map { String(format: "%02x", $0) }.joined() == digest)
            try encoder.encode(lifecycle).write(to: root.appendingPathComponent("lifecycle.json"), options: .withoutOverwriting)
            try JSONSerialization.data(withJSONObject: ["seconds": Date().timeIntervalSince(start), "metadata": result.metadata,
                "text": text, "semanticReview": "Response retained for inspection; frame consumption asserted independently"], options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent("result.json"), options: .withoutOverwriting)
            print("D_QWEN_MULTIFRAME", root.path, "seconds", Date().timeIntervalSince(start))
            await runtime.shutdown()
        } catch { await runtime.shutdown(); throw error }
    }
    @Test(.timeLimit(.minutes(720))) func textAndOrderedImagesThroughRuntime() async throws {
        let env = ProcessInfo.processInfo.environment
        let strategy: TextLoadingStrategy?
        if let value = env["D_TEST_QWEN_LOADING"] { strategy = try #require(TextLoadingStrategy(rawValue: value)) }
        else { strategy = nil }
        let revision = strategy == .ssdLayered
            ? try #require(env["D_TEST_QWEN_REVISION"])
            : env["D_TEST_QWEN_REVISION"] ?? "8b2b98c00a6b4d291155e4890773ca8f769aee53"
        let trace = Trace()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let model = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_VLM_DIR"]))
        let root = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("qwen-real-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let artifacts = root.appendingPathComponent("snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: false)
        let backend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: artifacts,
            maximumPromptTokens: 4096, maximumOutputTokens: 256), observer: { await trace.append($0) })
        let runtime = try InferenceRuntime(backends: [backend], configuration: try RuntimeConfiguration(memoryBudgetBytes: 15 * 1024 * 1024 * 1024))
        var images: [TextImageReference] = []
        for (index, component) in [UInt8(0), UInt8(255)].enumerated() {
            let bytes = Data(repeating: component, count: 64 * 64 * 4)
            let provider = try #require(CGDataProvider(data: bytes as CFData))
            let image = try #require(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let data = NSMutableData()
            let target = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(target, image, nil)
            #expect(CGImageDestinationFinalize(target))
            let url = root.appendingPathComponent("image-\(index).png")
            try (data as Data).write(to: url, options: .withoutOverwriting)
            images.append(.init(url: url, width: 64, height: 64, byteCount: UInt64(data.length),
                contentSHA256: SHA256.hash(data: data as Data).map { String(format: "%02x", $0) }.joined()))
        }
        do {
            if strategy == .ssdLayered {
                let request = InferenceRequest(model: .init(directory: model, revision: revision), input: .text(.init(
                    prompt: "Write a detailed poem in twelve long stanzas about the changing seasons.", maxTokens: 256,
                    temperature: 0, execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 1024),
                    thinking: .init(enableThinking: false), seed: 42, loadingStrategy: strategy)))
                let start = Date(), run = try await runtime.submit(request, backendID: backend.descriptor.id)
                var cancelled = false
                do {
                    for try await output in run.events {
                        if let text = output.safeTextDelta, !text.isEmpty, !cancelled { cancelled = true; await run.cancel() }
                    }
                } catch { if !cancelled { throw error } }
                let outcome = await run.outcome(), state = await runtime.snapshot()
                #expect(cancelled && outcome == .cancelled)
                #expect(state.activeRunID == nil && state.reservedBytes == 0)
                let lifecycle = await trace.forRun(request.id)
                #expect(lifecycle.last?.phase == .released)
                #expect(lifecycle.last?.memory.activeBytes == 0 && lifecycle.last?.memory.cacheBytes == 0)
                try encoder.encode(lifecycle).write(to: root.appendingPathComponent("cancel-lifecycle.json"), options: .withoutOverwriting)
                try JSONSerialization.data(withJSONObject: ["outcome": String(describing: outcome), "seconds": Date().timeIntervalSince(start), "cancelRequested": cancelled], options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("cancel-run.json"), options: .withoutOverwriting)
                print("D_QWEN_REAL cancelled and released", root.path)
            }
            var requests = [[], images].map { inputs in TextRequest(prompt: inputs.isEmpty ? "Return only this JSON object, no explanation: {\"answer\":42,\"ok\":true}" : "Compare the two images in their order. Answer only first or second: which is brighter?",
                    maxTokens: 256, temperature: 0,
                    execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 1024),
                    images: inputs.isEmpty ? nil : inputs, thinking: .init(enableThinking: false), seed: 42, loadingStrategy: strategy) }
            if let videoPath = env["D_TEST_QWEN_VIDEO_FILE"] {
                let url = URL(fileURLWithPath: videoPath), bytes = try Data(contentsOf: url)
                let duration = try await AVURLAsset(url: url).load(.duration).seconds
                requests.append(TextRequest(prompt: "Describe this short video briefly.", maxTokens: 256, temperature: 0,
                    execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 4096),
                    video: .init(url: url, byteCount: UInt64(bytes.count), contentSHA256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), durationSeconds: duration), thinking: .init(enableThinking: false), seed: 42, loadingStrategy: strategy))
            }
            let tool = TextToolDefinition(name: "read_number", description: "Read a stored integer", parameters: [
                "type": .string("object"), "properties": .object([:]), "required": .array([])])
            let conversationIndex = requests.count
            requests.append(TextRequest(prompt: "", maxTokens: 256, temperature: 0,
                execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 4096),
                messages: [
                    .init(role: .system, parts: [.text("Use the tool result as data. Answer with a single integer only.")]),
                    .init(role: .user, parts: [.text("Read the stored number and add one.")]),
                    .init(role: .assistant, parts: [], toolCalls: [.init(id: "call_0", name: "read_number", arguments: [:])]),
                    .init(role: .tool, parts: [.text("41")], toolCallID: "call_0")
                ], tools: [tool], thinking: .init(enableThinking: false), seed: 42, loadingStrategy: strategy))
            for (index, input) in requests.enumerated() {
                let request = InferenceRequest(model: .init(directory: model, revision: revision), input: .text(input))
                let estimate = try await backend.estimate(request)
                try encoder.encode(request).write(to: root.appendingPathComponent("request-\(index).json"), options: .withoutOverwriting)
                try encoder.encode(estimate).write(to: root.appendingPathComponent("estimate-\(index).json"), options: .withoutOverwriting)
                let start = Date(), run = try await runtime.submit(request, backendID: backend.descriptor.id)
                print("D_QWEN_REAL started", index, root.path)
                var text = "", deltas = 0
                for try await output in run.events { if let part = output.safeTextDelta, !part.isEmpty {
                    text += part; deltas += 1
                    if deltas == 1 || deltas % 16 == 0 { print("D_QWEN_REAL progress", index, deltas) }
                } }
                guard case .completed(let result) = await run.outcome() else { Issue.record("Qwen real run did not complete"); throw InferenceFailure.backendFailed("Qwen real run failed") }
                let response = try #require(result.textResponse)
                let final = try #require(response.finalText)
                #expect(response.finishReason == .stop)
                #expect(text == final && !final.isEmpty)
                #expect(!final.contains("<think>"))
                if index == 0 {
                    let object = try #require(JSONSerialization.jsonObject(with: Data(final.utf8)) as? [String: Any])
                    #expect(object["answer"] as? Int == 42 && object["ok"] as? Bool == true)
                } else if index == 1 {
                    #expect(final.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().contains("second"))
                } else if index == conversationIndex {
                    #expect(final.trimmingCharacters(in: .whitespacesAndNewlines) == "42")
                } else { #expect(final.split(whereSeparator: \.isWhitespace).count >= 3) }
                #expect(result.metadata["imageCount"] == String(input.images?.count ?? 0))
                #expect(result.metadata["modelRevision"] == request.model.revision)
                #expect(result.metadata["loadingStrategy"] == (strategy?.rawValue ?? "resident"))
                let lifecycle = await trace.forRun(request.id)
                try encoder.encode(lifecycle).write(to: root.appendingPathComponent("lifecycle-\(index).json"), options: .withoutOverwriting)
                let state = await runtime.snapshot()
                #expect(state.activeRunID == nil && state.reservedBytes == 0)
                #expect(lifecycle.last?.phase == .released)
                #expect(lifecycle.last?.memory.activeBytes == 0 && lifecycle.last?.memory.cacheBytes == 0)
                let evidence = try JSONSerialization.data(withJSONObject: ["seconds": Date().timeIntervalSince(start), "loadingStrategy": strategy?.rawValue ?? "resident", "metadata": result.metadata, "text": text, "response": try JSONSerialization.jsonObject(with: JSONEncoder().encode(response))], options: [.prettyPrinted, .sortedKeys])
                try evidence.write(to: root.appendingPathComponent("result-\(index).json"), options: .withoutOverwriting)
                print("D_QWEN_REAL complete", index, Date().timeIntervalSince(start))
                for image in images {
                    #expect(SHA256.hash(data: try Data(contentsOf: image.url)).map { String(format: "%02x", $0) }.joined() == image.contentSHA256)
                }
            }
            await runtime.shutdown()
        } catch { await runtime.shutdown(); throw error }
    }
}
}

// Timings stay in the opt-in test target. Forward planning and execution without
// reimplementing validation or allowing the next load before release() returns.
private actor SwitchTiming {
    struct Interval: Codable {
        let runID: UUID?
        let backend: String
        let start, end: Double
    }
    var intervals = [Interval]()
    var lifecycle = [MLXLifecycleEvent]()
    private var executing = [String: UUID]()
    func append(_ event: MLXLifecycleEvent) { lifecycle.append(event) }
    func begin(_ id: UUID, backend: String) {
        #expect(executing.isEmpty, "Overlapping executions before release")
        executing[backend] = id
    }
    func record(backend: String, start: Double, end: Double) {
        // A rejection before execute has no execution owner. Never borrow the previous ID.
        intervals.append(.init(runID: executing.removeValue(forKey: backend), backend: backend,
                               start: start, end: end))
    }
}

private struct TimedRelease: InferenceExecutionPlanning {
    let base: any InferenceExecutionPlanning
    let trace: SwitchTiming
    var descriptor: BackendDescriptor { base.descriptor }
    func estimate(_ request: InferenceRequest) async throws -> ResourceEstimate {
        try await base.estimate(request)
    }
    func lowMemoryPlans(for request: InferenceRequest) async throws -> [InferenceExecutionPlan] {
        try await base.lowMemoryPlans(for: request)
    }
    func validate(_ plan: InferenceExecutionPlan, for original: InferenceRequest) async throws {
        try await base.validate(plan, for: original)
    }
    func execute(_ request: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        await trace.begin(request.id, backend: String(describing: descriptor.id))
        return try await base.execute(request, emit: emit)
    }
    func execute(_ plan: InferenceExecutionPlan, for original: InferenceRequest,
                 emit: @escaping @Sendable (InferenceOutput) async throws -> Void) async throws -> InferenceResult {
        await trace.begin(original.id, backend: String(describing: descriptor.id))
        return try await base.execute(plan, for: original, emit: emit)
    }
    func release() async {
        let start = ProcessInfo.processInfo.systemUptime
        await base.release()
        let end = ProcessInfo.processInfo.systemUptime
        await trace.record(backend: String(describing: descriptor.id), start: start, end: end)
    }
}

/// One real submission. Persist only allowlisted facts, never raw model output or reasoning.
private struct QwenSample {
    var facts: [String: String] = [:]
    var times: [String: Double] = [:]
    var counts: [String: String] = [:]
    var events: [MLXLifecycleEvent] = []
    var releases: [SwitchTiming.Interval] = []
    var result: InferenceResult?
    var streamed = ""
    var idle = false
    var accepted: Bool { facts["accepted"] == "true" }

    mutating func failure(_ error: any Error) {
        facts["errorType"] = String(describing: type(of: error))
        facts["errorCode"] = String((error as NSError).code)
        if let failure = error as? InferenceFailure {
            // Retain the case name only. Associated values may contain paths or prompts.
            facts["failureCase"] = Mirror(reflecting: failure).children.first?.label
        }
        if case InferenceFailure.memoryBudgetExceeded(let required, let limit) = error {
            facts["required"] = String(required)
            facts["limit"] = String(limit)
        }
    }

    mutating func measure(_ request: InferenceRequest, backend: MLXQwenVLMBackend,
                          runtime: InferenceRuntime, trace: SwitchTiming) async {
        facts["runID"] = request.id.uuidString
        facts["accepted"] = "false"
        facts["pid"] = String(ProcessInfo.processInfo.processIdentifier)
        facts["revision"] = request.model.revision
        let before = await trace.intervals.count
        let start = ProcessInfo.processInfo.systemUptime
        var thoughts = 0
        do {
            let run = try await runtime.submit(request, backendID: backend.descriptor.id)
            do {
                for try await event in run.events {
                    let time = ProcessInfo.processInfo.systemUptime - start
                    if case .textPartial(_, let reason, _) = event, !reason.isEmpty {
                        thoughts += 1
                        if times["thought"] == nil && !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            times["thought"] = time
                        }
                    }
                    if let part = event.safeTextDelta, !part.isEmpty {
                        if times["answer"] == nil && !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            times["answer"] = time
                        }
                        times["lastBody"] = time
                        streamed += part
                    }
                }
            } catch {
                facts["streamError"] = String(describing: type(of: error))
                failure(error)
            }
            times["consumerEnd"] = ProcessInfo.processInfo.systemUptime - start
            let outcome = await run.outcome()
            times["outcome"] = ProcessInfo.processInfo.systemUptime - start
            if let record = await run.executionRecord() {
                facts["executionMethod"] = String(describing: record.method)
            }
            switch outcome {
            case .failed(let error):
                facts["outcome"] = "failed"
                failure(error)
            case .cancelled:
                facts["outcome"] = "cancelled"
            case .completed(let value):
                facts["outcome"] = "completed"
                result = value
                let keys: Set<String> = ["loadingStrategy", "promptTokens", "generationTokens", "reasoningTokenCount",
                    "bodyChannelTokenCount", "channelControlTokenCount", "terminationTokenKind", "terminationTokenID",
                    "mlxPeakBytes", "effectiveThinkingBudgetTokens", "effectiveThinking", "stopReason",
                    "reasoningEnd", "channelBoundaries", "consumerParsingSeconds", "firstSafeBodyDeltaTokenIndex",
                    "modelLoadSeconds", "inputPreparationSeconds", "prefillAndFirstTokenSeconds",
                    "backendToFirstTokenSeconds", "backendToFirstSafeBodyDeltaProducerSeconds",
                    "decodeIntervals", "decodeIntervalSeconds", "decodeTokensPerSecond",
                    "producerToConsumerCompletionSeconds", "imageCount", "visualTokens", "modelRevision"]
                counts = value.metadata.filter { keys.contains($0.key) }
            }
        } catch {
            facts["outcome"] = "submitFailed"
            failure(error)
        }
        facts["thoughtEvents"] = String(thoughts)
        facts["streamBytes"] = String(streamed.utf8.count)
        times["elapsed"] = ProcessInfo.processInfo.systemUptime - start
        let state = await runtime.snapshot()
        idle = state.activeRunID == nil && state.queuedRunIDs.isEmpty && state.reservedBytes == 0
        facts["idle"] = String(idle)
        facts["reservedBytes"] = String(state.reservedBytes)
        events = await trace.lifecycle.filter { $0.runID == request.id }
        releases = Array((await trace.intervals).dropFirst(before))
        if let first = events.first { times["start"] = first.uptimeSeconds - start }
        if let drain = events.last(where: { $0.phase == .drained }) {
            times["drained"] = drain.uptimeSeconds - start
        }
        let owned = releases.count == 1 && releases.first?.runID == request.id
            && releases.first?.backend == String(describing: backend.descriptor.id)
        facts["releaseMatched"] = String(owned)
        if owned, let interval = releases.first {
            times["releaseStart"] = interval.start - start
            times["releaseEnd"] = interval.end - start
        }
        let released = events.last?.phase == .released
        facts["released"] = String(released)
        if let last = events.last, released {
            facts["releasedActiveBytes"] = String(last.memory.activeBytes)
            facts["releasedCacheBytes"] = String(last.memory.cacheBytes)
        }
        guard let answer = result?.textResponse else { return }
        let body = answer.finalText ?? ""
        let sections = answer.rawText.components(separatedBy: "</think>")
        let closes = sections.count - 1
        facts["finish"] = answer.finishReason.rawValue
        facts["closeCount"] = String(closes)
        facts["doubleClose"] = String(closes >= 2)
        if closes > 0, let tail = sections.last {
            facts["afterLastCloseMatchesBody"] = String(!body.isEmpty &&
                tail.trimmingCharacters(in: .whitespacesAndNewlines) == body.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        facts["bodyBytes"] = String(body.utf8.count)
        facts["bodyMatchesStream"] = String(body.utf8.elementsEqual(streamed.utf8))
        facts["bodyHasControl"] = String(body.contains("</think>") || body.contains("<think>"))
        let safe = answer.finishReason == .stop && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && facts["bodyMatchesStream"] == "true" && facts["bodyHasControl"] == "false"
            && facts["streamError"] == nil
        let ordered = if let drain = events.last(where: { $0.phase == .drained }),
                         let last = events.last, let interval = releases.first {
            drain.uptimeSeconds <= interval.start && interval.start <= last.uptimeSeconds
                && last.uptimeSeconds <= interval.end
        } else { false }
        let expectedBudget = facts["budget"] == "off" ? nil : (facts["budget"] == "0" ? "3072" : facts["budget"])
        let matches = counts["effectiveThinking"] == (expectedBudget == nil ? "false" : "true")
            && counts["effectiveThinkingBudgetTokens"] == expectedBudget
        facts["verifiedTiming"] = String(ordered)
        facts["verifiedPolicy"] = String(matches)
        facts["accepted"] = String(safe && counts["loadingStrategy"] == facts["route"]
            && owned && released && idle && ordered && matches)
    }

    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        func save<T: Encodable>(_ value: T, _ name: String) throws {
            try encoder.encode(value).write(to: dir.appendingPathComponent(name), options: .withoutOverwriting)
        }
        try save(times, "times.json")
        try save(events, "lifecycle.json")
        try save(releases, "releases.json")
        try save(counts, "counts.json")
        if let response = result?.textResponse { try save(response.finishReason, "finish.json") }
        try save(facts, "facts.json")
    }
}

extension MLXHardwareTests {
    private func switchQuestion(_ q: URL, _ i: Int, _ budget: Int?, layered: Bool, fixed: Bool = false) -> InferenceRequest {
        let prompts = ["What is two plus two? Answer with the number only.",
                   "为冬日清晨的雪景写一句短诗。",
                   "Rewrite as a single short sentence: A quiet studio filled with morning light.",
                   "Ana has two more apples than Ben. Together they have 14. How many does Ana have?",
                   "开会前只剩五分钟，如何快速检查投影仪？用两条简短建议回答。",
                   "写两行描绘雨后车站的短诗，第二行要出现“灯”字。",
                   "Rewrite in active voice, keeping the date and number: On May 4, twelve prints were signed by Lin.",
                   "Mia arrived before Jo but after Sam. Jo arrived before Lee. List all four from earliest to latest."]
        let input = TextRequest(prompt: "", maxTokens: 4096, temperature: 1, topP: 0.95,
            execution: .init(profile: TextExecutionCapability.qwen35VLMProfile, maximumPromptTokens: 8192),
            messages: [.init(role: .user, parts: [.text(prompts[i])])],
            thinking: .init(enableThinking: budget == nil ? false : nil, thinkingBudgetTokens: budget),
            seed: 42, loadingStrategy: layered ? .ssdLayered : .resident,
            topK: 20, minP: 0, presencePenalty: 1.5, repetitionPenalty: 1)
        return .init(model: .init(directory: q, revision: "8b2b98c00a6b4d291155e4890773ca8f769aee53"),
                     input: .text(input), loadingSelection: (fixed || layered) ? nil : .automatic)
    }

    /// R4 defaults to six cells per index. For T10 launch a fresh filtered process per
    /// D_R5_TIMING_CELL (e.g. short-ssdLayered). Round 2 repeats after runtime release.
    @Test(.timeLimit(.minutes(240)), .enabled(if: ProcessInfo.processInfo.environment["D_R4_TIMING_DIR"] != nil))
    func compareAnswerLatency() async throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: try #require(env["D_R4_TIMING_DIR"]))
        let q = URL(fileURLWithPath: try #require(env["D_TEST_QWEN_VLM_DIR"]))
        let i = try #require(Int(env["D_R4_TIMING_INDEX"] ?? ""))
        try #require((0..<8).contains(i))
        let policies: [(String, Int?)] = [("off", nil), ("short", 64), ("auto", 0)]
        let selected = env["D_R5_TIMING_CELL"]
        let rounds = try #require(Int(env["D_R5_TIMING_ROUNDS"] ?? (selected == nil ? "1" : "2")))
        try #require(rounds == 1 || (rounds == 2 && selected != nil))
        var cells: [(String, Int?, String)] = []
        for (key, budget) in policies {
            for route in ["resident", "ssdLayered"] {
                let name = key + "-" + route
                if selected == nil || selected == name { cells.append((name, budget, route)) }
            }
        }
        try #require(!cells.isEmpty, "Unknown D_R5_TIMING_CELL")
        let trace = SwitchTiming()
        let backend = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: folder,
            maximumPromptTokens: 262144, maximumOutputTokens: 262144), observer: { await trace.append($0) })
        let runtime = try InferenceRuntime(backends: [TimedRelease(base: backend, trace: trace)],
                                           configuration: .init(memoryBudgetBytes: 12 << 30),
                                           decideLowMemory: { _ in .allowOnce })
        do {
            for (name, budget, route) in cells {
                let cell = folder.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: cell, withIntermediateDirectories: false)
                var previous: [String: String] = [:]
                for round in 1...rounds {
                    var dir = cell
                    if selected != nil {
                        dir = cell.appendingPathComponent("round-\(round)")
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                    }
                    let request = switchQuestion(q, i, budget, layered: route == "ssdLayered", fixed: true)
                    var sample = QwenSample()
                    sample.facts = ["index": String(i), "cell": name, "route": route, "round": String(round),
                                    "seed": "42", "budget": budget.map(String.init) ?? "off",
                                    "series": selected == nil ? "matrix" : "singleCell",
                                    "category": ["daily", "creative", "rewrite", "reasoning"][i % 4]]
                    await sample.measure(request, backend: backend, runtime: runtime, trace: trace)
                    if round == 2 {
                        sample.facts["previousRunID"] = previous["runID"]
                        sample.facts["previousReleased"] = previous["released"]
                        sample.facts["previousActiveBytes"] = previous["releasedActiveBytes"]
                        sample.facts["previousCacheBytes"] = previous["releasedCacheBytes"]
                        // A policy named resident or a faster repeat says nothing about retained weights.
                        let cleared = previous["releaseMatched"] == "true" && previous["released"] == "true"
                            && previous["releasedActiveBytes"] == "0" && previous["idle"] == "true"
                        let load = Double(sample.counts["modelLoadSeconds"] ?? "")
                        sample.facts["residencyEvidence"] = cleared && (load ?? 0) > 0
                            ? "releasedZeroActiveBytesThenLoadReported" : "unknown"
                    }
                    previous = sample.facts
                    try sample.write(to: dir)
                    if let text = sample.result?.textResponse?.finalText {
                        try Data(text.utf8).write(to: dir.appendingPathComponent("answer.txt"), options: .withoutOverwriting)
                    }
                    if !sample.accepted {
                        let failure = sample.facts["failureCase"] ?? sample.facts["errorType"] ?? "See facts.json"
                        try Data(failure.utf8).write(to: dir.appendingPathComponent("failure.txt"), options: .withoutOverwriting)
                        Issue.record("Latency sample failed for \(name) round \(round)")
                    }
                    if budget == nil { #expect(sample.times["thought"] == nil) }
                    try #require(sample.idle, "Runtime not idle")
                }
            }
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }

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
