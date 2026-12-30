import DTestSupport
import Foundation
import DInference
import Testing
@testable import DWorkbench

@Suite("VLM shared form and response closeout")
struct WorkflowLanguageCloseoutTests {
    @Test func orderedInputsCountRepeatedImageReferences() throws {
        let parts = Array(repeating: #"{"type":"image","index":0}"#, count: 9).joined(separator: ",")
        let messages = #"[{"role":"user","parts":[\#(parts)]}]"#
        #expect(try WorkflowLanguageMessageForm.imageUses(messages, count: 1) == 9)
        #expect(throws: DIssue.self) { try WorkflowLanguageMessageForm.imageUses(messages, count: 0) }
        #expect(throws: DIssue.self) { try WorkflowLanguageMessageForm.imageUses(messages, count: 2) }
    }

    @Test func declaredConversationBindsEachPictureAtItsOrderedPosition() throws {
        let json = """
        {"id":"fixture.ordered","repository":"fixture/ordered","revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "files":[{"path":"weights.bin","size":1,"sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}],
        "display":{"family":"Fixture","name":"Ordered","precision":"test","purposeKey":"fixture.intent"},
        "engine":{"id":"fixture.engine","minVersion":1,"config":{}},
        "tasks":[{"task":"text.generate","inputs":{"prompt":{"required":false},"messages":{"required":false,"maximum":8},
        "images":{"required":false,"maximum":1}},"output":{"format":"text/plain"},"parameters":[]}],
        "memory":{"bytes":1},"residency":["full"],"preparation":[],"offered":true,"verification":["ordered"]}
        """
        let model = try JSONDecoder().decode(EngineDeclaration.self, from: Data(json.utf8))
        try model.validate(engines: ["fixture.engine": 1], keys: ["fixture.intent"])
        let route = DeclaredModel(model: model, schema: try #require(model.tasks.first))
        #expect(route.ordered && !route.chatReady && !route.acceptsSeed)
        let base = try route.operation().definition.makeNode()
        let image = TextImageReference(url: URL(fileURLWithPath: "/fixture/source.png"), width: 3, height: 2,
                                       byteCount: 78, contentSHA256: String(repeating: "c", count: 64))
        func make(_ text: String) throws -> EngineInvocation {
            var node = base
            node.parameters["messagesJSON"] = .text(text)
            return try route.invocation(node, inputs: ["images": [.image(image)]],
                                        directory: URL(fileURLWithPath: "/fixture/task", isDirectory: true))
        }
        let text = #"[{"role":"user","parts":[{"type":"text","text":"before"},{"type":"image","index":0},{"type":"text","text":"after"}]}]"#
        let call = try make(text)
        let port = try #require(route.inputs.first { $0.id == "images" })
        let ref = WorkflowAssetReference(projectID: UUID(), assetID: UUID(),
            kind: .image, sha256: image.contentSHA256)
        let list = WorkflowValue.data(.list(element: .asset(.image),
            items: [.init(id: "picture", value: .asset(ref))]))
        #expect(try port.resolveAssets(list) == [ref])
        #expect(try port.resolveAssets(.asset(ref)) == [ref])
        let two = TextMessage(role: .user, parts: [.image(image), .image(image)])
        #expect(throws: InferenceFailure.self) {
            try model.invocation(for: .text, inputs: ["messages": [.message(two)]],
                                 parameters: [:], outputDirectory: call.outputDirectory)
        }
        let message = TextMessage(role: .user, parts: [.text("before"), .image(image), .text("after")])
        #expect(call.inputs == ["messages": [.message(message)]])
        func record(_ c: EngineInvocation) -> WorkflowAssetRecord {
            .init(reference: .init(projectID: UUID(), assetID: UUID(), kind: .text, sha256: image.contentSHA256),
                  operationID: base.operationID,
                  request: .init(model: .init(directory: call.outputDirectory, revision: model.revision), input: .declared(c)))
        }
        let inline = try route.invocation(base, inputs: ["prompt": [.text("prompt")], "images": [.image(image)]],
                                          directory: call.outputDirectory)
        let original = WorkflowArchive(assets: [record(call), record(call), record(inline)])
        let packed = try original.packingTextHistory()
        #expect(packed.messageTable?.count == 1 && packed.assets[2].messageEnd == nil)
        var bad = packed
        bad.assets[2].messageEnd = 0
        #expect(throws: ProjectStoreError.self) { try bad.unpackTextHistory() }
        var back = try JSONDecoder().decode(WorkflowArchive.self, from: JSONEncoder().encode(packed))
        try back.unpackTextHistory()
        #expect(back == original)
        let again = try back.packingTextHistory()
        #expect(again.messageTable == packed.messageTable)
        let remote = TextImageReference(url: try #require(URL(string: "https://example.invalid/source.png")),
            width: image.width, height: image.height, byteCount: image.byteCount, contentSHA256: image.contentSHA256)
        for invalid in [
            TextMessage(role: .user, parts: [.image(remote)]),
            TextMessage(role: .assistant, parts: [.image(image)]),
            TextMessage(role: .tool, parts: [.text("orphan")], toolCallID: "missing")
        ] {
            var damaged = packed
            damaged.messageTable = [.init(parent: nil, message: invalid)]
            var decoded = try JSONDecoder().decode(WorkflowArchive.self, from: JSONEncoder().encode(damaged))
            #expect(throws: ProjectStoreError.self) { try decoded.unpackTextHistory() }
        }
        let header = try #require(packed.assets.first?.request)
        guard case .declared(let bare) = header.input else { Issue.record("Wrong header"); return }
        let data = try JSONEncoder().encode(bare)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["parameters", "inputs"] {
            var damaged = root
            if key == "parameters" { damaged[key] = ["seed": 1] }
            else { damaged[key] = ["tools": [["text": ["_0": "unexpected"]]]] }
            let wrong = try JSONDecoder().decode(EngineInvocation.self, from: JSONSerialization.data(withJSONObject: damaged))
            var broken = packed
            broken.assets[0].request = header.replacingInput(.declared(wrong))
            #expect(throws: ProjectStoreError.self) { try broken.unpackTextHistory() }
        }

        for (json, code) in [
            (text.replacingOccurrences(of: "0", with: "1"), "workflow.issue.imagePartIndex"),
            (#"[{"role":"user","parts":[{"type":"text","text":"only"}]}]"#, "workflow.issue.messageUnusedMedia")
        ] {
            do {
                _ = try make(json)
                Issue.record("Unbound attachment")
            } catch let issue as DIssue {
                #expect(issue.code == code)
            }
        }
    }

    @Test func new9BNodeUsesBudgetWithoutChangingUnavoidableLoadOrSavedLimits() throws {
        let gib: UInt64 = 1 << 30
        let entries = try ModelCatalog.entries()
        let entry = try #require(entries.first { $0.id == "qwen35-9b-q4" })
        let weights = entry.files.filter { $0.path.hasSuffix(".safetensors") }.reduce(UInt64(0)) { $0 + $1.size }
        let small = WorkflowLanguageOperations.new9BLimits(weights: weights, budget: 12 * gib)
        #expect(small.input == 4096 && small.output == 4096)
        let limited = WorkflowLanguageOperations.new9BLimits(weights: weights, budget: 9 * gib, calibratedText: true)
        #expect(limited.input == 2048 && limited.output == 2048)
        let large = WorkflowLanguageOperations.new9BLimits(weights: weights, budget: 18 * gib)
        #expect(large.input == 8192 && large.output == 4096)
        let full = WorkflowLanguageOperations.new9BLimits(weights: 18 * gib, budget: 12 * gib)
        #expect(full.input == 8192 && full.output == 4096)
    }

    @Test func newLanguageLimitsRespectOutputAndContextWithoutMigratingSavedParameters() throws {
        for limit in [2048, 4096, 8192] {
            let defaults = WorkflowLanguageOperations.tokenDefaults(inputLimit: 32768, outputLimit: limit, context: 32768)
            #expect(defaults.input == 8192)
            #expect(defaults.output == min(4096, limit))
        }
        let shorter = WorkflowLanguageOperations.tokenDefaults(inputLimit: 8192, outputLimit: 8192, context: 8192)
        #expect(shorter.input == 4096 && shorter.output == 4096)
        let minimum = WorkflowLanguageOperations.tokenDefaults(inputLimit: 8192, outputLimit: 8192, context: 4096)
        #expect(minimum.input == 2048 && minimum.output == 2048)
        for id in ["d.model.language", WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38] {
            var node = try #require(WorkflowRegistry.standard.operation(id)).definition.makeNode()
            #expect(node.parameters["maximumOutputTokens"]?.integer == 4096)
            #expect(node.parameters["maximumPromptTokens"]?.integer == 8192)
            node.parameters["maximumOutputTokens"] = .integer(256)
            let restored = try JSONDecoder().decode(WorkflowNode.self, from: JSONEncoder().encode(node))
            #expect(restored.parameters["maximumOutputTokens"]?.integer == 256)
        }
    }

    @Test func explicitReasoningDefaultsDoNotBecomeAbsentOptions() throws {
        let model = try #require(DeclaredModel.supplied.first { $0.tasks.contains { $0.zeroThinkingBudget != nil } })
        let schema = try #require(model.tasks.first { $0.zeroThinkingBudget != nil })
        let route = DeclaredModel(model: model, schema: schema)
        var node = try route.operation().definition.makeNode()
        #expect(WorkflowTextSampling.outputLimitField(node) == "maximumOutput")
        node.parameters["thinking"] = .flag(true)
        node.parameters["thinkingBudget"] = .integer(0)
        let active = try route.parameters(node)
        #expect(active["thinking"] == .flag(true))
        #expect(active["thinkingBudget"] == .number(0))
        node.parameters["thinking"] = .flag(false)
        #expect(try route.parameters(node)["thinking"] == .flag(false))
        node.parameters["thinking"] = nil
        node.parameters["thinkingBudget"] = nil
        let old = try route.parameters(node)
        #expect(old["thinking"] == nil && old["thinkingBudget"] == nil)
    }

    @Test func samplingAdviceComesOnlyFromCompatibleDeclarations() throws {
        func schema(_ count: Int) throws -> EngineTaskSchema {
            let raw = """
            {"task":"text.generate","inputs":{"messages":{"required":true}},"output":{"format":"test"},
             "parameters":[],"recommendedSampling":{
              "thinking":{"topK":\(count),"temperature":0.6,"topP":0.8,"minP":0.1,"presencePenalty":0.7,"repetitionPenalty":1.1},
              "ordinary":{"topK":7,"temperature":0.4,"topP":0.7,"minP":0.2,"presencePenalty":0,"repetitionPenalty":1.2}}}
            """
            return try JSONDecoder().decode(EngineTaskSchema.self, from: Data(raw.utf8))
        }
        let declaration = try schema(33)
        let profile = try #require(WorkflowTextSampling.shared([declaration, declaration]))
        let on = try #require(WorkflowTextSampling.project(profile, thinking: true))
        let off = try #require(WorkflowTextSampling.project(profile, thinking: false))
        #expect(on["topK"] == .integer(33) && on["minP"] == .decimal(0.1))
        #expect(off["topK"] == .integer(7) && off["repetitionPenalty"] == .decimal(1.2))
        let incompatible = try schema(32)
        #expect(WorkflowTextSampling.shared([declaration, incompatible]) == nil)
        #expect(WorkflowTextSampling.shared([declaration, nil]) == nil)
        #expect(WorkflowTextSampling.shared([]) == nil)
        for (value, enabled) in [(WorkflowScalar.flag(true), true), (.flag(false), false),
                                 (.text("off"), false), (.text("on"), true), (.text("model"), true)] {
            #expect(WorkflowTextSampling.usesThinking(["thinking": value]) == enabled)
        }
    }

    @Test func reasoningDefaultsAndHistoricalRequests() throws {
        for (id, thinkingPresence) in [(WorkflowModelRoutes.qwen35, 1.5), (WorkflowModelRoutes.qwen38, 0)] {
            var node = try #require(WorkflowRegistry.standard.operation(id)).definition.makeNode()
            let row = try #require(WorkflowTextSampling.recommended(operationID: id, thinking: true))
            #expect(row.count == 6)
            #expect(row.allSatisfy { node.parameters[$0.key] == $0.value })
            #expect(row["presencePenalty"] == .decimal(thinkingPresence))
            let off = try #require(WorkflowTextSampling.recommended(operationID: id, thinking: false))
            #expect(off["temperature"] == .decimal(0.7) && off["topP"] == .decimal(0.8))
            #expect(node.parameters["thinkingBudgetTokens"] == .integer(0))
            #expect(try WorkflowLanguageMessageForm.thinking(node.parameters)?.thinkingBudgetTokens == 0)
            node.parameters["temperature"] = .decimal(0.7)
            node.parameters["topK"] = .integer(0)
            node.parameters["presencePenalty"] = .decimal(0)
            node.parameters.removeValue(forKey: "thinkingBudgetTokens")
            let restored = try JSONDecoder().decode(WorkflowNode.self, from: JSONEncoder().encode(node))
            #expect(restored.parameters == node.parameters)
            #expect(try WorkflowLanguageMessageForm.thinking(restored.parameters)?.thinkingBudgetTokens == nil)
            try WorkflowRegistry.standard.validate(restored)
            for budget in [-1, 4097] {
                node.parameters["thinkingBudgetTokens"] = .integer(budget)
                do {
                    try WorkflowRegistry.standard.validate(node)
                    Issue.record("Out-of-range reasoning budget was accepted")
                } catch let issue as DIssue { #expect(issue.code == "workflow.issue.thinkingBudgetRange") }
            }
        }
        for (maximum, limit) in [(4096, 3072), (64, 48), (1, 0)] {
            #expect(TextRequest.effectiveThinkingBudget(0, maxTokens: maximum) == limit)
            #expect(TextRequest.effectiveThinkingBudget(maximum, maxTokens: maximum) == maximum)
        }
        #expect(WorkflowTextSampling.recommended(operationID: "d.model.language", thinking: true) == nil)
    }

    @Test func layeredSupportUsesExactProfileAndPreservesSavedChoice() throws {
        let profiles = try TextModelProfiles.registeredVLM()
        #expect(profiles.contains { $0.quantizationBits == 4 })
        #expect(profiles.contains { $0.quantizationBits == 0 })
        for profile in profiles {
            let identity = "text:" + profile.revision
            #expect(!WorkflowModelRoutes.rejectsTextLoading(modelIdentity: identity, strategy: "ssdLayered"))
            #expect(!WorkflowModelRoutes.rejectsTextLoading(modelIdentity: identity, strategy: "resident"))
        }
        #expect(!WorkflowModelRoutes.rejectsTextLoading(modelIdentity: "Qwen3.5-9B-4bit", strategy: "ssdLayered"))
        #expect(!WorkflowModelRoutes.rejectsTextLoading(modelIdentity: nil, strategy: "ssdLayered"))
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:" + (try #require(profiles.first { $0.quantizationBits == 4 })).revision)
        node.parameters["loadingStrategy"] = .text("ssdLayered")
        let before = node
        #expect(!WorkflowModelRoutes.rejectsTextLoading(modelIdentity: node.parameters["modelID"]?.string, strategy: node.parameters["loadingStrategy"]?.string ?? ""))
        #expect(node == before)
        // Rendering preserves old selections. The backend still validates exact packed files.
        #expect(try WorkflowLanguageMessageForm.loadingStrategy(node.parameters) == .ssdLayered)
    }

    @Test func samplingConfigurationColdReadRetainsExplicitAndLegacyValues() throws {
        let registry = WorkflowRegistry.standard
        var node = try #require(registry.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["topK"] = .integer(20)
        node.parameters["minP"] = .decimal(0)
        node.parameters["presencePenalty"] = .decimal(1.5)
        node.parameters["repetitionPenalty"] = .decimal(1)
        node.parameters["maximumOutputTokens"] = .integer(32768)
        node.parameters["seed"] = .text("42")
        let read = try JSONDecoder().decode(WorkflowNode.self, from: JSONEncoder().encode(node))
        try registry.validate(read)
        #expect(read == node)
        for key in ["topK", "minP", "presencePenalty", "repetitionPenalty"] { node.parameters.removeValue(forKey: key) }
        let old = node
        try registry.validate(node)
        #expect(node == old)
        node.parameters["presencePenalty"] = .decimal(3)
        #expect(throws: (any Error).self) { try registry.validate(node) }
    }

    @Test func orderedMediaAndRoleFormPreservesMeaningAndRejectsUnusedInputs() throws {
        let image = TextImageReference(url: URL(fileURLWithPath: "/fixture/a.png"), width: 1, height: 1,
                                      byteCount: 3, contentSHA256: String(repeating: "a", count: 64))
        let json = #"[{"role":"system","parts":[{"type":"text","text":"Keep roles"}]},{"role":"user","parts":[{"type":"text","text":"before"},{"type":"image","index":0},{"type":"text","text":"after"}]}]"#
        let parsed = try WorkflowLanguageMessageForm.messages(json, images: [image], videos: [])
        let messages = try #require(parsed)
        #expect(messages.map(\.role) == [.system, .user])
        #expect(messages[1].parts == [.text("before"), .image(image), .text("after")])
        #expect(throws: (any Error).self) { try WorkflowLanguageMessageForm.messages(json, images: [], videos: []) }
        #expect(throws: (any Error).self) { try WorkflowLanguageMessageForm.messages(#"[{"role":"user","parts":[{"type":"text","text":"missing"}]}]"#, images: [image], videos: []) }
        #expect(throws: (any Error).self) { try WorkflowLanguageMessageForm.messages(#"[{"role":"user","content":"silently lost","parts":[{"type":"text","text":"known"}]}]"#, images: [], videos: []) }
    }
    @Test func optionalFormsDoNotMutateOldNodeAndSeedIsLossless() throws {
        let registry = WorkflowRegistry.standard
        var node = try #require(registry.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        for key in WorkflowLanguageMessageForm.optionalFields { node.parameters.removeValue(forKey: key) }
        let before = node
        try registry.validate(node)
        #expect(node == before)
        #expect(try WorkflowLanguageMessageForm.seed(["seed": .text(String(UInt64.max))]) == UInt64.max)
        #expect(throws: (any Error).self) { try WorkflowLanguageMessageForm.seed(["seed": .text("1e3")]) }
        #expect(try WorkflowLanguageMessageForm.thinking([:]) == nil)
        #expect(try WorkflowLanguageMessageForm.thinking(["thinking": .text("off")])?.enableThinking == false)
    }
    @Test @MainActor func explicitDirectoryReplacesOnlyItsInstallationBinding() throws {
        let suite = "D-closeout-model-binding-" + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let store = WorkflowModelBookmarks(settings: settings)
        let first = ModelID(rawValue: UUID()), second = ModelID(rawValue: UUID())
        try store.rememberInstallation(identity: "image:first", id: first)
        try store.rememberInstallation(identity: "text:second", id: second)
        try store.remember(identity: "image:first", kind: .image, name: "Explicit", bookmark: Data([1, 2, 3]))
        #expect(try store.installation(for: "image:first") == nil)
        #expect(try store.installation(for: "text:second") == second)
        #expect(try WorkflowModelBookmarks(settings: settings).entries().first?.name == "Explicit")
    }
}

private actor CloseoutResponseEngine: InferenceEngine {
    var response: TextResponse
    var calls = 0
    var requests: [InferenceRequest] = []
    var action: (@Sendable () async throws -> Void)?
    init(_ response: TextResponse) { self.response = response }
    func replaceResponse(_ value: TextResponse) { response = value }
    func beforeReturn(_ value: @escaping @Sendable () async throws -> Void) { action = value }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        calls += 1; requests.append(request); try await action?()
        let response = response
        return .init(id: request.id, events: AsyncThrowingStream { stream in
            if let text = response.finalText { stream.yield(.textDelta(text)) }; stream.finish()
        }, cancel: {}, outcome: { .completed(.init(textResponse: response)) })
    }
}

@MainActor extension WorkflowLanguageCloseoutTests {
    /// These tests drive the explicitly bounded CPU fixture through the real admission checks.
    @Test(arguments: [true, false])
    func explicitQwenRewritePublishesOnlyCompletedFinalText(qwen35: Bool) async throws {
        let revision = qwen35 ? "8b2b98c00a6b4d291155e4890773ca8f769aee53" : "fixture"
        let identity = "text:" + revision
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("rewrite-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("QA.dproject"), name: "fixture")
        let engine = CloseoutResponseEngine(.init(rawText: "<think>private</think>final", reasoningText: "private", finalText: "final", finishReason: .stop))
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let op = "d.text.rewrite"
        let service = WorkflowServices(store: store, session: session) { _, id in
            .init(identity: id, reference: .init(directory: root, revision: revision), backendID: "fixture",
                  operationID: qwen35 ? WorkflowModelRoutes.qwen35 : op,
                  textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256,
                      profile: qwen35 ? TextExecutionCapability.qwen35VLMProfile : TextExecutionCapability.qwen2Profile))
        }
        var node = try #require(WorkflowRegistry.standard.operation(op)?.definition.makeNode())
        node.parameters["modelID"] = .text(identity)
        node.parameters["fallbackText"] = .text("red flowers")
        if qwen35 {
            #expect(WorkflowModelRoutes.permitsSelection(operationID: op, modelID: identity))
            #expect(WorkflowModelRoutes.draftChoice(operationID: op, modelID: identity) != nil)
        }
        try service.beginPlan()
        let result = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:]))
        guard case .outputs(let outputs) = result, case .asset(let reference) = outputs["output"] else {
            Issue.record("Missing plain text asset"); return
        }
        #expect(try await store.workflowText(reference) == "final")
        let confirm = try #require(WorkflowRegistry.standard.operation("d.text.confirm")?.definition.makeNode())
        let review = try await service.executeCall(.init(node: confirm, stepID: UUID(), inputs: ["input": .asset(reference)]))
        guard case .reviewText(let candidate) = review else {
            Issue.record("Completed rewrite did not reach confirmation"); return
        }
        #expect(candidate == reference)
        #expect(try await service.readInputText(candidate) == "final")
        guard case .text(let request) = await engine.requests.first?.input else {
            Issue.record("Missing request"); return
        }
        #expect(request.prompt.contains("red flowers"))
        if qwen35 { #expect(request.thinking?.enableThinking == false) }
        let rejected: [TextResponse] = [
            .init(rawText: " \n\t", finalText: " \n\t", finishReason: .stop),
            .init(rawText: "partial", finalText: "partial", finishReason: .length),
            .init(rawText: "prefix", finalText: "prefix", finishReason: .incomplete),
            .init(rawText: "thinking", reasoningText: "thinking", finishReason: .stop),
            .init(rawText: "prefix", finalText: "prefix", toolCalls: [.init(id: "call", name: "none", arguments: [:])], finishReason: .stop),
            .init(rawText: "tool", finalText: "tool", toolCalls: [.init(id: "call", name: "none", arguments: [:])], finishReason: .toolCalls)
        ]
        for response in rejected {
            await engine.replaceResponse(response)
            try service.beginPlan()
            do {
                _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:]))
                Issue.record("Invalid rewrite proceeded to review")
            } catch let failure as WorkflowOutputValidationFailure {
                #expect(try await store.workflowTextResponse(failure.raw) == response)
                await #expect(throws: DIssue.self) { try await service.readInputText(failure.raw) }
            }
        }
        #expect(await engine.calls == 1 + rejected.count)
        try await store.close()
    }

    private func smallFixtureNode() throws -> WorkflowNode {
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["maximumPromptTokens"] = .integer(2048)
        node.parameters["maximumOutputTokens"] = .integer(256)
        return node
    }

    @Test func auxiliaryPriorityIsIdenticalAtSubmissionAndPublication() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("aux-priority-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: root.appendingPathComponent("Fixture.dproject"), name: "Auxiliary")
        let engine = CloseoutResponseEngine(.init(rawText: "result", finalText: "result", finishReason: .stop))
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root), backendID: "fixture", operationID: WorkflowModelRoutes.qwen35,
                  textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256, profile: TextExecutionCapability.qwen35VLMProfile))
        }
        try service.useBackgroundLanguageAdmission()
        var node = try smallFixtureNode()
        node.parameters["modelID"] = .text("text:fixture"); node.parameters["outputMode"] = .text("response")
        try service.beginPlan()
        #expect(throws: (any Error).self) { try service.useBackgroundLanguageAdmission() }
        let step = UUID()
        _ = try await service.executeCall(.init(node: node, stepID: step, inputs: [:]))
        let submitted = try #require(await engine.requests.first)
        let record = try #require(try await store.workflowState().archive?.assets.first { $0.request?.id == step })
        #expect(submitted.priority == .background && record.request == submitted)
        try await store.close()
    }

    @Test func longResponsePublishesOnceSurvivesOutputFailureReopenAndCopy() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("response-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("original.dproject"), name: "response")
        let long = String(repeating: "思考\"\n", count: 270_000)
        let response = TextResponse(rawText: long + "ok", reasoningText: long, finalText: "ok", finishReason: .stop)
        let engine = CloseoutResponseEngine(response)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root), backendID: "fixture", operationID: WorkflowModelRoutes.qwen35,
                  textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256, profile: TextExecutionCapability.qwen35VLMProfile))
        }
        var node = try smallFixtureNode()
        node.parameters["modelID"] = .text("text:fixture"); node.parameters["outputMode"] = .text("response")
        node.parameters["loadingStrategy"] = .text("ssdLayered")
        try service.beginPlan()
        var retained: WorkflowAssetReference?
        do { _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:])); Issue.record("Long reasoning must fail datum budget after durable publication") }
        catch let failure as WorkflowOutputValidationFailure { retained = failure.raw }
        let ref = try #require(retained)
        #expect(!service.hasPendingSaves)
        #expect(await engine.calls == 1)
        #expect(try await service.readLanguageResponse(ref) == response)
        #expect(try await service.readText(ref) == response.rawText)
        // Inspection keeps the raw record. A normal downstream input takes only the answer.
        let input = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: ["body": .asset(ref)])
        do {
            let forwarded = try await WorkflowTemplate.value(port: "body", fallback: "fallback",
                                                              context: input, services: service)
            #expect(forwarded.text.utf8.count == 2 && forwarded.text == "ok")
        } catch {
            Issue.record("Template input must not use the much larger raw response: \(error)")
        }
        let bytes = try await store.workflowData(ref)
        #expect(bytes.count > 1_048_576)
        let snapshot = try #require(try await store.workflowState().archive)
        #expect(snapshot.assets.first?.metadata["textResponse.v1"] == nil)
        guard case .text(let savedRequest) = snapshot.assets.first?.request?.input else { Issue.record("Missing text request"); return }
        #expect(savedRequest.loadingStrategy == .ssdLayered)
        #expect(try JSONEncoder().encode(snapshot).count < 64 * 1024)
        node.parameters["outputMode"] = .text("text")
        #expect(try await WorkflowLanguageOperations.outputs(raw: ref, node: node, services: service)["output"] == .data(.text("ok")))
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.workflowData(ref) == bytes)
        #expect(try await reopened.workflowText(ref) == response.rawText)
        let destination = try await ProjectStore.create(at: root.appendingPathComponent("copy.dproject"), name: "copy")
        let copied = try await destination.copyWorkflowAsset(ref, from: reopened)
        #expect(try await destination.workflowData(copied) == bytes)
        #expect(try await destination.workflowTextResponse(copied) == response)
        let copiedRecord = try #require(try await destination.workflowState().archive?.assets.first { $0.reference == copied })
        guard case .text(let copiedRequest) = copiedRecord.request?.input else { Issue.record("Missing copied request"); return }
        #expect(copiedRequest.loadingStrategy == .ssdLayered)
        let exportID = UUID()
        _ = try await destination.exportWorkflowAssets([copied], name: "text-recipe", exportID: exportID, directory: root)
        let recipe = try String(contentsOf: root.appendingPathComponent("text-recipe-" + exportID.uuidString + ".dexport/recipe.json"), encoding: .utf8)
        #expect(recipe.contains("ssdLayered"))
        #expect(!recipe.contains(root.path))
        try await destination.close(); try await reopened.close()
    }
    @Test func answerFilesAndAttachmentsDoNotPublishPrivateChannels() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("channel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root.appendingPathComponent("QA.dproject"), name: "fixture")
        let other = try await ProjectStore.create(at: root.appendingPathComponent("Other.dproject"), name: "second")
        let chat = ChatController(store: store) { throw DIssue("No inference") }
        await chat.load()
        let session = try chat.newSession()
        let value = TextResponse(rawText: "<think>private</think>final", reasoningText: "private", finalText: "final", finishReason: .stop)
        let bytes = try WorkflowTextResponseFile.encode(value)
        let ref = try await store.publishWorkflowAsset(data: bytes, mediaType: WorkflowTextResponseFile.mediaType, name: "result", operationID: "fixture").record.reference
        let token = try await store.readOnlyAsset(id: ref.assetID, reference: ref).token
        let target = root.appendingPathComponent("answer.txt")
        try await store.exportReadOnlyCopy(token, to: target)
        #expect(try Data(contentsOf: target) == Data("final".utf8))
        _ = try await chat.addAttachment(ref, name: "result", sessionID: session)
        #expect(chat.selectedSession?.attachments.last?.textSnapshot == "final")
        let share = try await other.publishWorkflowAsset(data: bytes, mediaType: WorkflowTextResponseFile.mediaType, name: "result", operationID: "fixture").record.reference
        await #expect(throws: DIssue.self) {
            try await chat.addDroppedAttachments([(share, other, "shared")], sessionID: session, isCurrent: { true })
        }
        #expect(await store.snapshot().assets.count == 1)
        let child = try await other.publishWorkflowAsset(data: Data("final".utf8), mediaType: "text/plain",
            name: "plain derivative", parents: [share], operationID: "d.text.remove-blank-lines").record.reference
        await #expect(throws: DIssue.self) {
            try await chat.addSharedAttachment(child, from: other, name: "derived", sessionID: session)
        }
        #expect(await store.snapshot().assets.count == 1)
        let id = UUID()
        _ = try await store.exportWorkflowAssets([ref], name: "out", exportID: id, directory: root)
        let folder = root.appendingPathComponent("out-" + id.uuidString + ".dexport")
        #expect((try? Data(contentsOf: folder.appendingPathComponent("1.txt"))) == Data("final".utf8))
        #expect(try await store.workflowData(ref) == bytes)
        try await store.close(); try await other.close()
    }
    @Test func legacyMetadataResponseStillReadsAndDoesNotExecuteTools() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("old-response-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "legacy response")
        let response = TextResponse(rawText: "preamble<tool_call>untrusted</tool_call>", finalText: "preamble", toolCalls: [.init(id: "call_1", name: "no_execute", arguments: [:])], finishReason: .toolCalls)
        let ref = try await store.publishWorkflowAsset(data: Data(response.rawText.utf8), mediaType: "text/plain", name: "old", operationID: "fixture",
            details: ["textResponse.v1": String(decoding: JSONEncoder().encode(response), as: UTF8.self)]).record.reference
        let engine = CloseoutResponseEngine(response)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, _ in throw DIssue("No loading") }
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        do { _ = try await WorkflowLanguageOperations.outputs(raw: ref, node: node, services: service); Issue.record("Tool preamble cannot become final text") }
        catch let error as WorkflowOutputValidationFailure { #expect(error.raw == ref) }
        node.parameters["outputMode"] = .text("response")
        let result = try await WorkflowLanguageOperations.outputs(raw: ref, node: node, services: service)
        #expect(result["raw"] == .asset(ref))
        #expect(await engine.calls == 0)
        try await store.close()
    }
}

@MainActor extension WorkflowLanguageCloseoutTests {
    @Test func responseManifestSyncFailureReconcilesOnlyOwnExactBytes() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("response-sync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for tamper in [false, true] {
            let store = try await ProjectStore.create(at: root.appendingPathComponent("\(tamper).dproject"), name: "sync failure")
            let data = try WorkflowTextResponseFile.encode(.init(rawText: "完整原文", finalText: "完整原文", finishReason: .stop))
            let id = UUID()
            do {
                _ = try await store.publishWorkflowAsset(data: data, mediaType: WorkflowTextResponseFile.mediaType, metadata: .init(), name: "result", parents: [], operationID: "fixture", stepID: nil, request: nil, details: [:], assetID: id, checkpoint: { stage in
                    if case .manifestPublished = stage { throw ProjectStoreError.io("controlled post-rename directory sync failure") }
                }); Issue.record("Expected injected sync failure")
            } catch let error as ProjectStoreError { if case .io = error {} else { Issue.record("Wrong failure") } }
            if tamper {
                let path = store.rootURL.appendingPathComponent(ProjectStore.manifestFilename)
                var bytes = try Data(contentsOf: path); bytes.append(Data("\n".utf8)); try bytes.write(to: path)
                do { _ = try await store.workflowState(); Issue.record("Unowned manifest bytes accepted") }
                catch { #expect(error as? ProjectStoreError == .externalModification) }
                // No restore: the controlled external bytes remain for this fixture's lifetime.
            } else {
                // This method constructs its candidate before commit reconciles the pending rename.
                // It must not overwrite the newly published response with an older manifest.
                do { _ = try await store.createTextDocument(name: "interleaved", text: "保留"); Issue.record("Stale candidate committed") }
                catch let error as ProjectStoreError { if case .io = error {} else { Issue.record("Wrong stale write failure") } }
                #expect(await store.snapshot().assets.filter { $0.id == id }.count == 1)
                _ = try await store.createTextDocument(name: "interleaved", text: "保留")
                let published = try await store.publishWorkflowAsset(data: data, mediaType: WorkflowTextResponseFile.mediaType, name: "result", operationID: "fixture", assetID: id)
                #expect(try await store.workflowData(published.record.reference) == data)
                #expect(await store.snapshot().assets.filter { $0.id == id }.count == 1)
                try await store.flush(); try await store.close()
                let reopened = try await ProjectStore.open(at: store.rootURL)
                #expect(try await reopened.workflowData(published.record.reference) == data)
                try await reopened.close()
            }
        }
    }
    @Test func responseDiskRetryDoesNotGenerateAgain() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("response-retry-" + UUID().uuidString + ".dproject")
        let moved = root.appendingPathExtension("offline")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: moved) }
        let store = try await ProjectStore.create(at: root, name: "retry")
        let response = TextResponse(rawText: "ok", finalText: "ok", finishReason: .stop)
        let engine = CloseoutResponseEngine(response)
        await engine.beforeReturn { try FileManager.default.moveItem(at: root, to: moved) }
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        var leases = 0
        let service = WorkflowServices(store: store, session: session) { _, identity in
            leases += 1
            return .init(identity: identity, reference: .init(directory: root), backendID: "fixture", operationID: WorkflowModelRoutes.qwen35, textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256, profile: TextExecutionCapability.qwen35VLMProfile))
        }
        var node = try smallFixtureNode(); node.parameters["modelID"] = .text("text:fixture")
        let context = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: [:])
        try service.beginPlan()
        do { _ = try await service.executeCall(context); Issue.record("Missing volume must fail") }
        catch { #expect(error is WorkflowSaveFailure) }
        #expect(service.hasPendingSaves)
        try FileManager.default.moveItem(at: moved, to: root)
        try service.beginPlan(); _ = try await service.executeCall(context)
        #expect(!service.hasPendingSaves && leases == 1)
        #expect(await engine.calls == 1)
        try await store.close()
    }
}

@MainActor extension WorkflowLanguageCloseoutTests {
    @Test func explicitMemoryBudgetReachesRuntimeWithoutChangingModelOrOldNodes() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("language-budget-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "budget")
        let engine = CloseoutResponseEngine(.init(rawText: "ok", finalText: "ok", finishReason: .stop))
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root), backendID: "fixture", operationID: WorkflowModelRoutes.qwen35,
                  textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256, profile: TextExecutionCapability.qwen35VLMProfile))
        }
        let registry = WorkflowRegistry.standard
        var node = try smallFixtureNode()
        node.parameters["modelID"] = .text("text:fixture")
        node.parameters["topK"] = .integer(20)
        node.parameters["minP"] = .decimal(0)
        node.parameters["presencePenalty"] = .decimal(1.5)
        node.parameters["repetitionPenalty"] = .decimal(1)
        for (budget, strategy): (Int?, String?) in [(nil, nil), (0, "resident"), (15, "ssdLayered")] {
            node.parameters["memoryBudgetGiB"] = budget.map(WorkflowScalar.integer)
            node.parameters["loadingStrategy"] = strategy.map(WorkflowScalar.text)
            let before = node
            try registry.validate(node)
            #expect(node == before)
            try service.beginPlan()
            _ = try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:]))
            let request = try #require(await engine.requests.last)
            let expectedBytes: UInt64? = budget == 15 ? 15 * 1_073_741_824 : nil
            #expect(request.memoryBudgetBytes == expectedBytes)
            guard case .text(let text) = request.input else { Issue.record("Expected text"); return }
            #expect(text.loadingStrategy == strategy.flatMap(TextLoadingStrategy.init(rawValue:)))
            #expect(text.topK == 20 && text.minP == 0 && text.presencePenalty == 1.5 && text.repetitionPenalty == 1)
            #expect(request.model.directory == root)
        }
        for invalid: WorkflowScalar in [.integer(-1), .integer(Int.max), .text("15"), .decimal(15)] {
            node.parameters["memoryBudgetGiB"] = invalid
            #expect(throws: (any Error).self) { try registry.validate(node) }
            #expect(throws: (any Error).self) { try WorkflowLanguageMessageForm.memoryBudgetBytes(node.parameters) }
        }
        node.parameters["memoryBudgetGiB"] = nil
        for route in [WorkflowModelRoutes.qwen35, WorkflowModelRoutes.qwen38] {
            var invalidNode = try #require(registry.operation(route)?.definition.makeNode())
            for invalid: WorkflowScalar in [.text("unsupported"), .integer(1), .decimal(0)] {
                invalidNode.parameters["loadingStrategy"] = invalid
                #expect(throws: (any Error).self) { try registry.validate(invalidNode) }
                #expect(throws: (any Error).self) { try WorkflowLanguageMessageForm.loadingStrategy(invalidNode.parameters) }
            }
        }
        #expect(await engine.calls == 3)
        try await store.close()
    }
}


private actor PreviewCloseoutEngine: InferenceEngine {
    private var continuation: AsyncThrowingStream<InferenceOutput, Error>.Continuation?
    private var completed: RunOutcome = .cancelled
    var ready: Bool { continuation != nil }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        let pair = AsyncThrowingStream<InferenceOutput, Error>.makeStream()
        continuation = pair.continuation
        return .init(id: request.id, events: pair.stream,
            cancel: { await self.end(.cancelled) }, outcome: { await self.outcome() })
    }
    func think(_ value: String = "intermediate") {
        continuation?.yield(.textPartial(raw: value, reasoning: value, text: ""))
    }
    func send(_ text: String) { continuation?.yield(.textDelta(text)) }
    func end(_ value: RunOutcome) { completed = value; continuation?.finish(); continuation = nil }
    private func outcome() -> RunOutcome { completed }
}

@MainActor extension WorkflowLanguageCloseoutTests {
    private func previewService(store: ProjectStore, engine: PreviewCloseoutEngine,
                                operation: String = WorkflowModelRoutes.qwen35) -> WorkflowServices {
        let session = WorkbenchSession(engine: engine, backendID: "fixture",
            status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let profile = operation == "d.model.language" ? TextExecutionCapability.qwen2Profile : TextExecutionCapability.qwen35VLMProfile
        return WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: store.rootURL), backendID: "fixture", operationID: operation,
                textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 4096, profile: profile))
        }
    }

    @Test(arguments: ["off", "no-channel", "controls"])
    func hiddenThoughtNeverPublishesEvenAtFinalDrain(_ mode: String) async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("hidden-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "hidden")
        let engine = PreviewCloseoutEngine()
        let operation = mode == "no-channel" ? "d.model.language" : WorkflowModelRoutes.qwen35
        let service = previewService(store: store, engine: engine, operation: operation)
        var node = try #require(WorkflowRegistry.standard.operation(operation)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        if mode == "off" { node.parameters["thinking"] = .text("off") }
        service.languageThoughtPreviewChanged = { _, _ in Issue.record("Unexpected thought preview") }
        service.languageReasoningChanged = { _, active in #expect(!active) }
        try service.beginPlan()
        let task = Task { try await service.executeCall(.init(node: node, stepID: UUID(), inputs: [:])) }
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { await engine.ready }
        guard await engine.ready else {
            task.cancel()
            _ = await task.result
            try await store.close()
            Issue.record("No submitted run")
            return
        }
        await engine.think(mode == "controls" ? "\n\t\u{0000}\u{001B}\u{200B}\u{2066}" : "hidden")
        await engine.send("ok")
        await engine.end(.completed(.init(textResponse: .init(rawText: "ok", finalText: "ok", finishReason: .stop))))
        _ = try await task.value
        try await store.close()
    }

    private func startPreviewChat(store: ProjectStore, service: WorkflowServices, engine: PreviewCloseoutEngine)
        async throws -> (ChatController, UUID, UUID) {
        let chat = ChatController(store: store, isTemporary: true) { service }
        await chat.load()
        let other = try chat.newSession()
        let owner = try chat.newSession(initialDraft: "question")
        var node = try smallFixtureNode()
        node.parameters["modelID"] = .text("text:fixture")
        try chat.updateConfiguration(node, sessionID: owner)
        try await chat.send(sessionID: owner)
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { await engine.ready }
        try #require(await engine.ready)
        return (chat, owner, other)
    }

    @Test func r52CompletionKeepsVisibleAttemptAndAnswer() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("continuous-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "continuous")
        let engine = PreviewCloseoutEngine()
        let service = previewService(store: store, engine: engine)
        let (chat, owner, _) = try await startPreviewChat(store: store, service: service, engine: engine)
        await engine.think()
        await engine.send("answer")
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { chat.selectedSession?.attempts.last?.answerBody == "answer" }
        let first = try #require(chat.selectedSession?.attempts.last)
        try #require(first.answerBody == "answer" && first.status == .running)
        let leaf = try #require(chat.selectedSession?.selectedLeafID)
        var phases: [String] = []
        func sample() -> Bool {
            guard let current = chat.selectedSession, current.id == owner, current.selectedLeafID == leaf,
                  let attempt = current.attempts.last, attempt.id == first.id,
                  attempt.assistantMessageID == first.assistantMessageID, attempt.userMessageID == first.userMessageID,
                  current.messages.contains(where: { $0.id == first.assistantMessageID }),
                  attempt.answerBody == "answer" else { return false }
            if phases.last != attempt.status.rawValue { phases.append(attempt.status.rawValue) }
            return true
        }
        #expect(sample())
        await engine.end(.completed(.init(textResponse: .init(rawText: "intermediate</think>answer", reasoningText: "intermediate", finalText: "answer", finishReason: .stop))))
        for _ in 0..<5000 where chat.isRunning {
            try #require(sample())
            try await Task.sleep(for: .microseconds(100))
        }
        await chat.waitForCompletion()
        #expect(sample())
        #expect(chat.selectedSession?.attempts.last?.status == .completed)
        print("R52 anonymous continuity", phases)
        try await chat.flush()
        #expect(try await store.chatState().sessions.first(where: { $0.id == owner })?.attempts.last?.id == first.id)
        try await store.close()
    }

    @Test func chatThoughtStaysWithItsSubmissionAndOutOfRunningCheckpoints() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("thought-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "thought")
        let engine = PreviewCloseoutEngine()
        let service = previewService(store: store, engine: engine)
        let (chat, owner, other) = try await startPreviewChat(store: store, service: service, engine: engine)
        let attempt = try #require(chat.selectedSession?.attempts.last)
        let first = chat.thoughtPreview
        let late = service.languageThoughtPreviewChanged
        late(UUID(), "wrong request")
        #expect(first.text.isEmpty)
        await engine.think("first")
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { !first.text.isEmpty }
        #expect(first.text == "first")
        try chat.selectSession(other)
        await engine.think("第二")
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { first.text == "first第二" }
        #expect(first.text == "first第二")
        #expect(chat.selectedSession?.attempts.isEmpty == true)
        try await chat.flush()
        let saved = try await store.chatState()
        let running = try #require(saved.sessions.first(where: { $0.id == owner })?.attempts.last)
        #expect(running.id == attempt.id && running.status == .running)
        #expect(running.rawText.isEmpty && running.response == nil)
        let checkpoint = try JSONEncoder().encode(saved)
        #expect(!String(decoding: checkpoint, as: UTF8.self).contains("first第二"))
        #expect(try await store.workflowAssets(forStepID: attempt.id).isEmpty)
        try chat.selectSession(owner)
        #expect(chat.thoughtPreview === first)
        await chat.cancel()
        #expect(first.text.isEmpty)
        #expect(chat.selectedSession?.attempts.last?.response?.reasoningText == "first第二")
        #expect(chat.selectedSession?.attempts.last?.response?.finalText == nil)

        try await chat.regenerate(attempt.userMessageID, sessionID: owner)
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { await engine.ready }
        try #require(await engine.ready)
        let second = chat.thoughtPreview
        let secondID = try #require(chat.activeAttemptID)
        #expect(first !== second)
        late(attempt.id, "stale")
        late(secondID, "wrong owner")
        #expect(second.text.isEmpty)
        await engine.think("new")
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { !second.text.isEmpty }
        #expect(second.text == "new" && first.text.isEmpty)
        await engine.send("\n\n")
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { chat.selectedSession?.attempts.last?.rawText == "\n\n" }
        #expect(chat.selectedSession?.attempts.last?.rawText == "\n\n" && chat.displayPhase == .reasoning)
        await engine.send("answer")
        try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { chat.displayPhase != .reasoning }
        #expect(chat.selectedSession?.attempts.last?.rawText == "\n\nanswer" && chat.displayPhase != .reasoning)
        service.languageThoughtPreviewChanged(secondID, "late after body")
        #expect(second.text == "new")
        try await chat.discardTemporary()
        service.languageThoughtPreviewChanged(secondID, "after discard")
        #expect(second.text.isEmpty && !chat.isLoaded)
        try await store.close()
    }

    @Test func transientPreviewHandsOffAcceptedContentBeforeSavingEveryTerminalOutcome() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("preview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for end in ["success", "failure", "cancel", "empty", "integrity", "cleanup"] {
            let store = try await ProjectStore.create(at: root.appendingPathComponent(end + ".dproject"), name: end)
            let engine = PreviewCloseoutEngine()
            let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
            let service = WorkflowServices(store: store, session: session) { _, identity in
                .init(identity: identity, reference: .init(directory: root), backendID: "fixture", operationID: WorkflowModelRoutes.qwen35,
                    textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256, profile: TextExecutionCapability.qwen35VLMProfile))
            }
            var node = try smallFixtureNode()
            node.parameters["modelID"] = .text("text:fixture"); node.parameters["outputMode"] = .text("text")
            let id = UUID(); var received: [(UUID, String)] = []
            var reasoning: [Bool] = []
            service.languageReasoningChanged = { step, active in
                #expect(step == id)
                reasoning.append(active)
            }
            service.languagePreviewChanged = { received.append(($0, $1)) }
            try service.beginPlan()
            let task = Task { try await service.executeCall(.init(node: node, stepID: id, inputs: [:])) }
            try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { await engine.ready }
            guard await engine.ready else { task.cancel(); Issue.record("No submitted run"); continue }
            if end == "success" {
                await engine.think()
                try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { reasoning.last == true }
                #expect(reasoning == [true])
                #expect(received.allSatisfy { $0.1.isEmpty })
            }
            if end != "empty" { await engine.send("你好🌍") }
            if end != "empty" { try await waitForTestState(polls: 500, onTimeout: { Issue.record($0) }) { received.last?.1 == "你好🌍" } }
            #expect(received.last?.0 == id && received.last?.1 == (end == "empty" ? "" : "你好🌍"))
            #expect((try await store.workflowState().archive?.assets ?? []).isEmpty)
            if end == "success" { #expect(reasoning == [true, false]) }
            switch end {
            case "success": await engine.end(.completed(.init(textResponse: .init(rawText: "intermediate你好🌍", reasoningText: "intermediate", finalText: "你好🌍", finishReason: .stop))))
            case "failure", "empty": await engine.end(.failed(.backendFailed("controlled failure")))
            case "integrity": await engine.end(.failed(.inputIntegrityChanged("controlled file change")))
            case "cleanup": await engine.end(.failed(.resourceCleanupUnconfirmed("controlled cleanup")))
            default: await service.cancel()
            }
            let result = await task.result
            if end == "success" {
                if case .failure(let error) = result { Issue.record("Unexpected failure: \(error)") }
                #expect((try await store.workflowState().archive?.assets ?? []).count == 1)
            } else if end == "empty" {
                if case .success = result { Issue.record("Empty must not succeed") }
                #expect((try await store.workflowState().archive?.assets ?? []).isEmpty)
            } else {
                if case .success = result { Issue.record("Partial must not succeed") }
                let assets = try await store.workflowState().archive?.assets ?? []
                #expect(assets.count == 1)
                let raw = try #require(assets.first?.reference)
                let content = try await store.workflowLanguageContent(raw)
                #expect(content.rawText == "你好🌍" && content.response == nil)
                let expected: WorkflowLanguageEnd.Cause = end == "cancel" ? .stopped : end == "integrity" ? .inputIntegrity : end == "cleanup" ? .cleanupUnconfirmed : .executionError
                #expect(content.end?.cause == expected)
                if content.end?.inspectionOnly == true {
                    await #expect(throws: DIssue.self) { try await service.readText(raw) }
                    #expect(try await store.workflowText(raw) == "你好🌍")
                }
                if case .failure(let error) = result {
                    let failure = try #require(error as? WorkflowOutputValidationFailure)
                    #expect(failure.raw == raw)
                }
            }
            #expect(received.last?.0 == id && received.last?.1 == (end == "empty" ? "" : "你好🌍"))
            let expectedRaw: String? = end == "empty" ? nil : (end == "success" ? "intermediate你好🌍" : "你好🌍")
            #expect(service.retainedLanguageContent(stepID: id)?.rawText == expectedRaw)
            #expect(service.activity.current?.phase == (end == "success" ? "completed" : end == "cancel" ? "cancelled" : "failed"))
            #expect(service.activity.current?.finished == true)
            try await store.close()
        }
    }
}

@MainActor extension WorkflowLanguageCloseoutTests {
    @Test func terminalEnvelopeDoesNotDuplicateRawAndPreservesLegacyAndRawOnly() throws {
        let raw = String(repeating: "中e\u{301}👩🏽‍💻", count: 100_000)
        let response = TextResponse(rawText: raw, reasoningText: raw, finishReason: .incomplete)
        let old = try WorkflowTextResponseFile.encode(response)
        let current = WorkflowLanguageContent(rawText: raw, response: response, end: .init(.length))
        let bytes = try WorkflowTextResponseFile.encode(current)
        #expect(bytes.count < old.count + 128)
        #expect(try WorkflowTextResponseFile.decodeContent(bytes) == current)
        #expect(try WorkflowTextResponseFile.decode(old) == response)
        let unparsed = WorkflowLanguageContent(rawText: raw, end: .init(.stopped))
        #expect(try WorkflowTextResponseFile.decodeContent(WorkflowTextResponseFile.encode(unparsed)) == unparsed)
        #expect(throws: DIssue.self) { try WorkflowTextResponseFile.decode(WorkflowTextResponseFile.encode(unparsed)) }
    }

    @Test func interruptedPublicationObstructionRetainsOwnerAndSaveRetryCannotRunAgain() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("partial-obstruction-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "partial")
        let obstruction = root.appendingPathComponent("WorkflowAssets")
        try Data("protected fixture".utf8).write(to: obstruction)
        let response = TextResponse(rawText: "partial answer", finalText: "partial answer", finishReason: .length)
        let engine = CloseoutResponseEngine(response)
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let service = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root), backendID: "fixture", operationID: WorkflowModelRoutes.qwen35,
                textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256, profile: TextExecutionCapability.qwen35VLMProfile))
        }
        var node = try smallFixtureNode()
        node.parameters["modelID"] = .text("fixture"); node.parameters["outputMode"] = .text("text")
        let context = WorkflowExecutionContext(node: node, stepID: UUID(), inputs: [:])
        try service.beginPlan()
        do { _ = try await service.executeCall(context); Issue.record("Expected obstruction") }
        catch let failure as WorkflowSaveFailure { #expect(failure.languageEnd?.cause == .length) }
        #expect(service.hasPendingPublication(stepID: context.stepID))
        #expect(service.retainedPublicationContext(stepID: context.stepID)?.node == node)
        #expect(service.retainedLanguageContent(stepID: context.stepID)?.rawText == response.rawText)
        #expect(try String(contentsOf: obstruction, encoding: .utf8) == "protected fixture")
        #expect(await engine.calls == 1)
        // Remove only the test-created obstruction; the original app path is never touched.
        try FileManager.default.removeItem(at: obstruction)
        var reference: WorkflowAssetReference?
        do { _ = try await service.retryQuickPublications(context); Issue.record("Saved partial must not become a completed output") }
        catch let failure as WorkflowOutputValidationFailure { reference = failure.raw; #expect(failure.end.cause == .length) }
        #expect(!service.hasPendingSaves)
        #expect(await engine.calls == 1)
        let ref = try #require(reference)
        let model = try #require(try DeclaredModel.catalog.get().models.first { m in m.tasks.contains { $0.task == .text } })
        let route = DeclaredModel(model: model, schema: try #require(model.tasks.first { $0.task == .text }))
        do {
            _ = try await route.outputs(ref, host: service)
            Issue.record("Declared text cannot turn a saved partial into a completed result")
        } catch let failure as WorkflowOutputValidationFailure {
            #expect(failure.raw == ref && failure.end.cause == .length)
        }
        #expect(await engine.calls == 1)
        #expect(try await store.workflowLanguageContent(ref).response == response)
        #expect((try await store.workflowState().archive?.assets ?? []).count == 1)
        try await store.close()
        let reopened = try await ProjectStore.open(at: root)
        #expect(try await reopened.workflowLanguageContent(ref).end?.cause == .length)
        #expect(try await reopened.workflowText(ref) == response.rawText)
        try await reopened.close()
    }
}

@MainActor extension WorkflowLanguageCloseoutTests {
    private func partialFixture() async throws -> (ProjectStore, CloseoutResponseEngine, WorkflowServices) {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("partial-owner-" + UUID().uuidString + ".dproject")
        let store = try await ProjectStore.create(at: root, name: "Partial owners")
        let engine = CloseoutResponseEngine(.init(rawText: "保留 partial", finalText: "保留 partial", finishReason: .length))
        let session = WorkbenchSession(engine: engine, backendID: "fixture", status: { .init(activeRunID: nil, phase: nil, queuedRunIDs: []) }, shutdown: {}, cleanup: {}, validateModel: { _ in })
        let services = WorkflowServices(store: store, session: session) { _, identity in
            .init(identity: identity, reference: .init(directory: root), backendID: "fixture", operationID: WorkflowModelRoutes.qwen35,
                textCapability: .init(maximumPromptTokens: 2048, maximumOutputTokens: 256, profile: TextExecutionCapability.qwen35VLMProfile))
        }
        return (store, engine, services)
    }
    @Test func workflowRecomputeKeepsOriginalPartialRunAndCreatesFreshCall() async throws {
        let (store, engine, services) = try await partialFixture()
        let controller = WorkflowController(services: services); await controller.load()
        controller.addNode(operationID: WorkflowModelRoutes.qwen35)
        let node = try #require(controller.graph?.nodes.last)
        controller.setParameter(nodeID: node.id, key: "maximumPromptTokens", value: .integer(2048))
        controller.setParameter(nodeID: node.id, key: "maximumOutputTokens", value: .integer(256))
        controller.setParameter(nodeID: node.id, key: "modelID", value: .text("text:fixture"))
        await engine.replaceResponse(.init(rawText: "更早成功", finalText: "更早成功", finishReason: .stop))
        await controller.run(target: node.id, only: true)
        let earlier = try #require(controller.runs.last)
        #expect(earlier.status == .completed)
        await engine.replaceResponse(.init(rawText: "保留 partial", finalText: "保留 partial", finishReason: .length))
        await controller.run(target: node.id, only: true)
        let original = try #require(controller.runs.last)
        #expect(original.status == .failed && original.steps.first?.languageEnd?.cause == .length)
        await engine.replaceResponse(.init(rawText: "完整 complete", finalText: "完整 complete", finishReason: .stop))
        await controller.resume(runID: original.id)
        #expect(controller.runs.count == 3 && controller.runs[0] == earlier && controller.runs[1] == original)
        let next = try #require(controller.runs.last)
        #expect(next.id != original.id && next.steps.first?.id != original.steps.first?.id)
        #expect(next.status == .completed && next.steps.first?.languageEnd?.interrupted != true)
        #expect(await engine.calls == 3)
        #expect(next.steps.first?.repeatRequested == true)
        let output = try #require(next.steps.first?.outputs["raw"]?.asset)
        #expect(try await store.workflowLanguageContent(output).rawText == "完整 complete")
        try await controller.close(); try await store.close()
    }
    @Test func quickSaveRecoveryRetainsValidationCauseWithoutGeneratingAgain() async throws {
        let (store, engine, services) = try await partialFixture()
        await engine.replaceResponse(.init(rawText: "{ broken", finalText: "{ broken", finishReason: .stop))
        let quick = QuickGenerationController(store: store) { services }; await quick.load()
        quick.select(operationID: WorkflowModelRoutes.qwen35, modelID: "text:fixture")
        let draft = try #require(quick.draft)
        quick.setParameter("maximumPromptTokens", value: .integer(2048), draftID: draft.id)
        quick.setParameter("maximumOutputTokens", value: .integer(256), draftID: draft.id)
        quick.setParameter("outputMode", value: .text("json"), draftID: draft.id)
        quick.setDataConfiguration(.init(schema: .record([.init("required", .text)])), draftID: draft.id)
        #expect(quick.canStart, "Fixture must satisfy the production input contract: \(quick.inputIssue ?? "none")")
        services.publicationCheckpoint = { stage in if case .assetDurable = stage { throw ProjectStoreError.io("controlled asset durable failure") } }
        quick.start(); await quick.waitForCompletion()
        #expect(quick.pendingSaveRunID != nil && services.hasPendingSaves)
        let oldID = try #require(quick.state.runs.last?.id)
        services.publicationCheckpoint = nil
        await quick.retrySave()
        #expect(quick.state.runs.last?.id == oldID && quick.state.runs.last?.languageEnd?.cause == .invalidOutput)
        #expect(quick.state.runs.last?.status == .failed && !services.hasPendingSaves)
        #expect(await engine.calls == 1)
        let cold = QuickGenerationController(store: store) { throw DIssue("Cold read cannot infer") }; await cold.load()
        #expect(cold.state.runs.last?.languageEnd?.cause == .invalidOutput)
        #expect((try await store.workflowAssets(forStepID: oldID)).count == 1)
        try await quick.prepareForTermination(); try await store.close()
    }
}

@MainActor extension WorkflowLanguageCloseoutTests {
    @Test func liveThoughtDisclosureSurvivesReselectionAndOnlyCollapsesOnceForTheAnswer() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"]))
            .appendingPathComponent("disclosure-" + UUID().uuidString + ".dproject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await ProjectStore.create(at: root, name: "disclosure")
        let engine = PreviewCloseoutEngine()
        let service = previewService(store: store, engine: engine)
        let (chat, owner, other) = try await startPreviewChat(store: store, service: service, engine: engine)
        let id = try #require(chat.activeAttemptID)
        service.languageThoughtPreviewChanged(id, "a")
        #expect(chat.thoughtPreview.isExpanded)
        chat.thoughtPreview.isExpanded = false
        try chat.selectSession(other)
        service.languageThoughtPreviewChanged(id, "ab")
        try chat.selectSession(owner)
        #expect(!chat.thoughtPreview.isExpanded && chat.thoughtPreview.text == "ab")
        chat.thoughtPreview.isExpanded = true
        service.languagePreviewChanged(id, "\n\n")
        #expect(chat.thoughtPreview.isExpanded)
        service.languagePreviewChanged(id, "\n\nanswer")
        #expect(!chat.thoughtPreview.isExpanded)
        chat.thoughtPreview.isExpanded = true
        service.languagePreviewChanged(id, "\n\nanswer!")
        #expect(chat.thoughtPreview.isExpanded)
        try await chat.discardTemporary()
        try await store.close()
    }
}
