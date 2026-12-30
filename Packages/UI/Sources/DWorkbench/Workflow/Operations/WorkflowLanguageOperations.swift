import DInference
import Foundation

/// New language nodes use typed values; historical M0 operation IDs retain their meaning.
enum WorkflowLanguageOperations {
    // Prefer the output allowance while reserving the minimum input in a short context.
    // Frozen nodes serialize their own parameters; this policy is never applied on decode.
    static func tokenDefaults(inputLimit: Int, outputLimit: Int, context: Int) -> (input: Int, output: Int) {
        let inputFloor = min(2048, inputLimit)
        let output = min(4096, outputLimit, context - inputFloor)
        return (min(8192, inputLimit, context - output), output)
    }

    static func tokenDefaults(visual: Bool) -> (input: Int, output: Int) {
        let context = visual ? 262_144 : 32_768
        return tokenDefaults(inputLimit: context, outputLimit: visual ? 262_144 : 8192, context: context)
    }

    /// Creation hint only. Mirrors the 9B resident geometry in
    /// QwenLayeredResourceEstimate, before media or a prompt exists.
    /// Admission still uses the exact files, tokenizer, media and runtime budget.
    static func new9BLimits(weights: UInt64, budget: UInt64, calibratedText: Bool = false) -> (input: Int, output: Int) {
        let overhead: UInt64 = (64 + 512) * 1_048_576
        let recurrent: UInt64 = 24 * 32 * 128 * 192 * 4
        let convolution: UInt64 = 24 * 3 * 4 * (2 * 16 * 192 + 32 * 128)
        let fixed = overhead + 2 * (recurrent + convolution)
        // If loading alone exceeds the budget, shrinking a prompt cannot help.
        let transient = calibratedText ? 256 * 1_048_576 : weights
        guard weights > 0, budget > overhead, weights < budget - overhead,
              transient <= budget - overhead - weights else {
            return tokenDefaults(visual: true)
        }
        for (input, output) in [(8192, 4096), (6144, 4096), (4096, 4096), (3072, 3072), (2048, 2048)] {
            let prompt = UInt64(input), tokens = prompt + UInt64(output)
            let kv = ((tokens + 255) / 256 * 256) * 131_072
            let workspace = tokens * 16_384 + prompt * 131_072
            let projection = prompt * 248_320 * 4
            if weights + fixed + kv + workspace + projection <= budget { return (input, output) }
        }
        return (2048, 2048)
    }

    static let operations: [WorkflowOperation] = [language,
        makeLanguage(id: WorkflowModelRoutes.qwen35, title: "Qwen3.5-9B", visual: true, skipsPriorReasoningForNewQuery: true),
        makeLanguage(id: WorkflowModelRoutes.qwen38, title: "Qwen3.8-27B", visual: true), video]
        + compiledOperations(CompiledTextRegistration.all)
    static let modelField = WorkflowFieldDefinition("modelID", "模型内容身份", .text(multiline: false), .text(""))
    static let language = makeLanguage(id: "d.model.language", title: "Qwen2.5 Instruct · 兼容", visual: false)

    // One definition per operation, including withdrawn definitions for saved graphs.
    // Availability and installation checks belong to selection and admission.
    static func compiledOperations(_ registrations: [CompiledTextRegistration]) -> [WorkflowOperation] {
        let groups = Dictionary(grouping: registrations, by: \.operation)
        return groups.keys.sorted().compactMap { id in
            guard let models = groups[id], let contract = models.first else { return nil }
            // Conflicting contracts must not depend on registration order.
            guard Set(models.map(\.revision)).count == models.count, models.allSatisfy({
                $0.maximumPromptTokens == contract.maximumPromptTokens &&
                $0.maximumOutputTokens == contract.maximumOutputTokens &&
                $0.contextTokens == contract.contextTokens && $0.defaultInput == contract.defaultInput &&
                $0.defaultOutput == contract.defaultOutput && $0.temperature == contract.temperature &&
                $0.topP == contract.topP && $0.orderedMessages == contract.orderedMessages &&
                $0.rewrite == contract.rewrite && $0.layered == contract.layered &&
                $0.device == contract.device && $0.capability == contract.capability
            }) else { return nil }
            // Ordered turns carry text only. No implicit tools or reasoning channels.
            let fields: [WorkflowFieldDefinition] = [
                .init("task", "任务", .text(multiline: true), .text("Write a short creative proposal."), localizesDefaultText: true),
                .init("outputMode", "输出", .choice(["text", "json"]), .text("text"))
            ] + (contract.orderedMessages ? WorkflowLanguageMessageForm.fields.filter { $0.id == "messagesJSON" } : [])
                + compiledParameters(contract)
            let definition = WorkflowOperationDefinition(id: id, title: contract.title,
                detail: language.definition.detail, inputs: language.definition.inputs,
                outputs: language.definition.outputs, fields: fields, modelKind: .text, quickCategory: .text)
            return WorkflowOperation(definition: definition, validate: { node in
                let identity = try WorkflowScalarReader.text("modelID", in: node)
                let selected = identity.isEmpty ? contract : models.first { identity == "text:" + $0.revision }
                guard node.operationID == id, let selected else {
                    throw DIssue("Incompatible model", nodeID: node.id, code: "workflow.issue.modelCapabilityMismatch")
                }
                try validateCompiledParameters(node, contract: selected)
                switch node.parameters["outputMode"] {
                case .text("text"): break
                case .text("json"):
                    guard let schema = node.dataConfiguration?.schema else {
                        throw DIssue(nodeID: node.id, code: "workflow.issue.jsonSchemaRequired")
                    }
                    try WorkflowStructuredText.validateSchema(schema)
                default:
                    throw DIssue(nodeID: node.id, code: "workflow.issue.outputModeInvalid")
                }
            }, execute: language.execute)
        }
    }

    static func compiledParameters(_ contract: CompiledTextRegistration) -> [WorkflowFieldDefinition] {
        [
            .init("maximumPromptTokens", "输入 token 上限", .integer, .integer(contract.defaultInput)),
            .init("maximumOutputTokens", "输出 token 上限", .integer, .integer(contract.defaultOutput)),
            .init("temperature", "温度", .decimal, .decimal(contract.temperature)),
            .init("topP", "Top P", .decimal, .decimal(contract.topP)), modelField
        ] + WorkflowLanguageMessageForm.loadingFields(layered: contract.layered)
    }

    static func validateCompiledParameters(_ node: WorkflowNode, contract: CompiledTextRegistration) throws {
        let rewrite = node.operationID == "d.text.rewrite"
        guard (rewrite ? contract.rewrite : node.operationID == contract.operation),
              node.control == nil, node.assetReference == nil, node.librarySources == nil,
              node.dataConfiguration.map({ !rewrite && $0 == WorkflowDataConfiguration(schema: $0.schema) }) ?? true else {
            throw DIssue("Incompatible model", nodeID: node.id, code: "workflow.issue.modelCapabilityMismatch")
        }
        let input = try WorkflowScalarReader.integer("maximumPromptTokens", in: node)
        let output = try WorkflowScalarReader.integer("maximumOutputTokens", in: node)
        guard input > 0, input <= contract.maximumPromptTokens,
              output > 0, output <= contract.maximumOutputTokens,
              input <= contract.contextTokens, output <= contract.contextTokens - input else {
            throw DIssue(nodeID: node.id, code: "workflow.issue.textTokenRangeInvalid")
        }
        let temperature = try WorkflowScalarReader.decimal("temperature", in: node)
        let topP = try WorkflowScalarReader.decimal("topP", in: node)
        // TextRequest stores Float. Reject overflow and positive values rounded to zero.
        if temperature != 0 {
            try WorkflowLimits.range(temperature, Double(Float.leastNonzeroMagnitude)...Double(Float.greatestFiniteMagnitude),
                                     field: "temperature", node: node)
        }
        try WorkflowLimits.positiveUnit(topP, field: "topP", node: node)
        try WorkflowLimits.positiveUnit(Double(Float(topP)), field: "topP", node: node)
        let loading = try WorkflowLanguageMessageForm.loadingStrategy(node.parameters)
        guard contract.layered || loading != .ssdLayered else {
            throw DIssue(nodeID: node.id, code: "workflow.issue.textLoadingInvalid")
        }
        _ = try WorkflowLanguageMessageForm.memoryBudgetBytes(node.parameters)
        // Inputs can be connected later. Check just the declared request controls here.
        let capability = contract.capability
        let turns = try WorkflowLanguageMessageForm.messages(node.parameters["messagesJSON"]?.string ?? "",
                                                             images: [], videos: [])
        if let turns, turns.isEmpty || !contract.orderedMessages || !(node.parameters["task"]?.string ?? "").isEmpty {
            throw DIssue("Invalid message sequence.", code: "workflow.issue.orderedMessageConflict")
        }
        try capability.validate(TextRequest(prompt: "", maxTokens: output,
            temperature: Float(temperature), topP: Float(topP),
            execution: .init(profile: capability.profile, maximumPromptTokens: input),
            messages: turns, loadingStrategy: loading))
    }

    static func makeLanguage(id: String, title: String, visual: Bool,
                             skipsPriorReasoningForNewQuery: Bool = false) -> WorkflowOperation {
        let tokens = tokenDefaults(visual: visual)
        let sampling = WorkflowTextSampling.recommended(operationID: id, thinking: true) ?? [:]
        let visualInputs: [WorkflowPortDefinition] = visual ? [
            .init("images", "有序参考图像", kinds: [.image, .list], required: false, assetListKind: .image),
            .init("video", "视频（2 FPS抽帧，无音频理解）", kinds: [.video, .list], required: false, assetListKind: .video)] : []
        let visualFields: [WorkflowFieldDefinition] = visual ? [
            .init("thinkingBudgetTokens", "Maximum reasoning tokens", .integer, .integer(0)),
            .init("topK", "Top K", .integer, sampling["topK"] ?? .integer(0)),
            .init("minP", "Min P", .decimal, sampling["minP"] ?? .decimal(0)),
            .init("presencePenalty", "Presence penalty", .decimal, sampling["presencePenalty"] ?? .decimal(0)),
            .init("repetitionPenalty", "Repetition penalty", .decimal, sampling["repetitionPenalty"] ?? .decimal(1)),
            .init("minimumPixels", "每图最小像素（0使用模型配置）", .integer, .integer(0)),
            .init("maximumPixels", "每图最大像素（0使用模型配置）", .integer, .integer(0)),
            .init("maximumVideoFrames", "抽帧安全预算", .integer, .integer(64)),
            .init("chatTemplateOverride", "聊天模板 Jinja（留空使用模型原模板）", .text(multiline: true), .text(""))] : []
        return WorkflowOperation(definition: .init(id: id, title: title, detail: "任务生成文字；可配置 JSON 解析与结构校验，不是原生约束解码。",
        inputs: [.init("task", "任务", kinds: [.text], required: false), .init("content", "内容", kinds: [.text], required: false)] + visualInputs,
        outputs: [.init("output", "结果", kinds: WorkflowDataKind.allCases), .init("raw", "原始模型文字", kinds: [.text])],
        fields: [.init("task", "任务", .text(multiline: true), .text("Write a short creative proposal."), localizesDefaultText: true),
            .init("outputMode", "输出", .choice(visual ? ["text", "json", "response"] : ["text", "json"]), .text("text")),
            .init("maximumPromptTokens", "输入 token 上限", .integer, .integer(tokens.input)),
            .init("maximumOutputTokens", "输出 token 上限", .integer, .integer(tokens.output)),
            .init("temperature", "温度", .decimal, sampling["temperature"] ?? .decimal(0.7)), .init("topP", "Top P", .decimal, sampling["topP"] ?? .decimal(0.95)), modelField] + visualFields + (visual ? WorkflowLanguageMessageForm.fields : WorkflowLanguageMessageForm.planningFields), modelKind: .text, quickCategory: .text,
                skipsPriorReasoningForNewQuery: skipsPriorReasoningForNewQuery),
        validate: { node in
            guard (1...(visual ? 262144 : 32768)).contains(try WorkflowScalarReader.integer("maximumPromptTokens", in: node)),
                  (1...(visual ? 262144 : 8192)).contains(try WorkflowScalarReader.integer("maximumOutputTokens", in: node)) else { throw DIssue(code: "workflow.issue.textTokenRangeInvalid") }
            if let value = node.parameters["thinkingBudgetTokens"] {
                guard visual, let budget = value.integer, budget >= 0,
                      let maximum = node.parameters["maximumOutputTokens"]?.integer, budget <= maximum else {
                    throw DIssue("Maximum reasoning tokens must be between zero and the maximum output tokens.", code: "workflow.issue.thinkingBudgetRange")
                }
            }
            try WorkflowLimits.nonnegative(WorkflowScalarReader.decimal("temperature", in: node), field: "temperature", node: node)
            guard let mode = node.parameters["outputMode"]?.string, (visual ? ["text", "json", "response"] : ["text", "json"]).contains(mode) else { throw DIssue(code: "workflow.issue.outputModeInvalid") }
            if mode == "json" {
                guard let schema = node.dataConfiguration?.schema else { throw DIssue(code: "workflow.issue.jsonSchemaRequired") }
                try WorkflowStructuredText.validateSchema(schema)
            }
            let p = try WorkflowScalarReader.decimal("topP", in: node)
            guard p > 0 && p <= 1 else { throw DIssue(code: "workflow.issue.topPRange") }
            let sampling = TextRequest(prompt: "",
                topK: node.parameters["topK"] == nil ? nil : try WorkflowScalarReader.integer("topK", in: node),
                minP: node.parameters["minP"] == nil ? nil : Float(try WorkflowScalarReader.decimal("minP", in: node)),
                presencePenalty: node.parameters["presencePenalty"] == nil ? nil : Float(try WorkflowScalarReader.decimal("presencePenalty", in: node)),
                repetitionPenalty: node.parameters["repetitionPenalty"] == nil ? nil : Float(try WorkflowScalarReader.decimal("repetitionPenalty", in: node)))
            try sampling.validateSampling()
            _ = try WorkflowLanguageMessageForm.loadingStrategy(node.parameters)
            _ = try WorkflowLanguageMessageForm.memoryBudgetBytes(node.parameters)
            if visual {
                if let template = node.parameters["chatTemplateOverride"] {
                    guard case .text(let source) = template, source.utf8.count <= 65_536 else {
                        throw DIssue(code: "workflow.issue.chatTemplateSize")
                    }
                }
                _ = try WorkflowLanguageMessageForm.thinking(node.parameters)
                _ = try WorkflowLanguageMessageForm.seed(node.parameters)
                _ = try WorkflowLanguageMessageForm.tools(node.parameters["toolsJSON"]?.string ?? "")
                let min = try WorkflowScalarReader.integer("minimumPixels", in: node)
                let max = try WorkflowScalarReader.integer("maximumPixels", in: node)
                guard min >= 0, max >= 0, min == 0 || max == 0 || min <= max,
                      try WorkflowScalarReader.integer("maximumVideoFrames", in: node) > 0 else { throw DIssue(code: "workflow.issue.visionBudgetInvalid") }
            }
        }, execute: { context, services in
            let task = try await text(context.inputs["task"], fallback: context.node.parameters["task"]?.string ?? "", services: services)
            let content = try await context.inputs["content"].asyncText(services)
            let raw = try await services.generateLanguage(task: task, content: content, context: context)
            return .outputs(try await outputs(raw: raw, node: context.node, services: services))
        })
    }
    @MainActor static func requireCompleted(_ raw: WorkflowAssetReference,
                                            services: any WorkflowOperationServices) async throws {
        do {
            let end = try await services.readLanguageEnd(raw)
            if let end, end.interrupted {
                throw WorkflowOutputValidationFailure(raw: raw, reason: end.diagnostic ?? end.cause.rawValue, end: end)
            }
        } catch let failure as WorkflowOutputValidationFailure { throw failure }
        catch { throw WorkflowOutputValidationFailure(raw: raw, reason: error.localizedDescription,
                                                      end: .init(.invalidOutput, diagnostic: error.localizedDescription)) }
    }
    @MainActor static func outputs(raw: WorkflowAssetReference, node: WorkflowNode,
                                   services: any WorkflowOperationServices) async throws -> [String: WorkflowValue] {
        do {
            try await requireCompleted(raw, services: services)
            let response = try await services.readLanguageResponse(raw)
            let output: WorkflowDatum
            if node.parameters["outputMode"]?.string == "response" {
                guard let response else { throw DIssue(code: "workflow.issue.structuredResponseMissing") }
                output = try responseValue(response, raw: raw)
            } else {
                let value: String
                if let response {
                    guard response.toolCalls.isEmpty, response.finishReason != .toolCalls, response.finishReason != .incomplete else {
                        throw DIssue(code: "workflow.issue.responseNeedsInspection")
                    }
                    guard let final = response.finalText, !final.isEmpty else {
                        throw DIssue(code: "workflow.issue.finalAnswerMissing")
                    }
                    if node.parameters["outputMode"]?.string == "json", response.finishReason != .stop {
                        throw DIssue(code: "workflow.issue.unfinishedResponseNotJSON")
                    }
                    value = final
                } else { value = try await services.readText(raw) }
                if node.parameters["outputMode"]?.string == "json" {
                    guard let schema = node.dataConfiguration?.schema else { throw DIssue(code: "workflow.issue.jsonSchemaRequired") }
                    output = try WorkflowStructuredText.parse(value, as: schema)
                } else { output = .text(value) }
            }
            try output.validate()
            return ["output": .data(output), "raw": .asset(raw)]
        } catch let failure as WorkflowOutputValidationFailure { throw failure }
        catch { throw WorkflowOutputValidationFailure(raw: raw, reason: error.localizedDescription, end: .init(.invalidOutput, diagnostic: error.localizedDescription)) }
    }
    private static func responseValue(_ response: TextResponse, raw: WorkflowAssetReference) throws -> WorkflowDatum {
        let callFields: [WorkflowRecordField] = [.init("id", .text), .init("name", .text),
            .init("argumentsJSON", .text), .init("validationError", .optional(.text))]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let calls = try response.toolCalls.enumerated().map { index, call in
            WorkflowDataItem(id: String(index), value: .record(schema: callFields, fields: [
                "id": .text(call.id), "name": .text(call.name),
                "argumentsJSON": .text(String(decoding: try encoder.encode(call.arguments), as: UTF8.self)),
                "validationError": call.validationError.map(WorkflowDatum.text) ?? .none(.text)]))
        }
        let fields: [WorkflowRecordField] = [.init("rawResponse", .asset(.text)), .init("reasoningText", .optional(.text)),
            .init("finalText", .optional(.text)), .init("toolCalls", .list(.record(callFields))), .init("finishReason", .text)]
        return .record(schema: fields, fields: ["rawResponse": .asset(raw),
            "reasoningText": response.reasoningText.map(WorkflowDatum.text) ?? .none(.text),
            "finalText": response.finalText.map(WorkflowDatum.text) ?? .none(.text),
            "toolCalls": .list(element: .record(callFields), items: calls), "finishReason": .text(response.finishReason.rawValue)])
    }
    static let video = WorkflowOperation(definition: .init(id: "d.video.generate", title: "Wan2.1-T2V-1.3B", detail: "Wan2.1 T2V；不支持首尾帧或图像条件。",
        inputs: [.init("prompt", "提示", kinds: [.text], required: false)], outputs: [.init("output", "视频", kinds: [.video])],
        fields: [.init("loadingStrategy", "加载方式（精度不变）", .choice(["automatic", "resident", "ssdLayered"]), .text("automatic")),
            .init("promptText", "提示", .text(multiline: true), .text("")),
            .init("negativePrompt", "负向提示", .text(multiline: true), .text("")),
            .init("width", "宽", .integer, .integer(WorkflowVideoPresets.fullPreview.width)),
            .init("height", "高", .integer, .integer(WorkflowVideoPresets.fullPreview.height)),
            .init("frameCount", "帧数 4n+1", .integer, .integer(WorkflowVideoPresets.fullPreview.frameCount)),
            .init("frameRate", "帧率", .integer, .integer(WorkflowVideoPresets.fullPreview.frameRate)),
            .init("memoryBudgetGiB", "显式内存预算 GiB（0使用运行时策略）", .integer, .integer(0)),
            .init("steps", "步数", .integer, .integer(WorkflowVideoPresets.fullPreview.steps)),
            .init("guidance", "引导", .decimal, .decimal(WorkflowVideoPresets.fullPreview.guidance)),
            .init("scheduleShift", "采样偏移", .decimal, .decimal(WorkflowVideoPresets.fullPreview.scheduleShift)),
            .init("seed", "种子", .text(multiline: false), .text("42")), modelField], modelKind: .video, quickCategory: .video),
        validate: { node in
            _ = try WorkflowVideoDraftParameters.frameRate(node.parameters)
            _ = try WorkflowVideoDraftParameters.memoryBudgetBytes(node.parameters)
        },
        execute: { context, services in .outputs(["output": .asset(try await services.generateVideo(context: context))]) })

    @MainActor static func text(_ value: WorkflowValue?, fallback: String = "", services: any WorkflowOperationServices) async throws -> String {
        guard let value else { return fallback }
        if let text = value.datum?.text { return text }
        if let ref = value.asset, ref.kind == .text { return try await services.readInputText(ref) }
        throw DIssue(code: "workflow.issue.textOrTextAssetRequired")
    }
}
private extension Optional where Wrapped == WorkflowValue {
    @MainActor func asyncText(_ services: any WorkflowOperationServices) async throws -> String? {
        guard let value = self else { return nil }
        return try await WorkflowLanguageOperations.text(value, services: services)
    }
}
struct WorkflowOutputValidationFailure: LocalizedError {
    let raw: WorkflowAssetReference
    let reason: String
    var end: WorkflowLanguageEnd = .init(.invalidOutput)
    var stopped: Bool { end.cause == .stopped }
    var errorDescription: String? { end.diagnostic ?? reason }

}
