import DMLXBackend
import DInference
import Foundation
import MLXLMCommon

public typealias MLXQwenVLMBackend = NativeEngineHost<VisionTextEngine>

public extension NativeEngineHost where Implementation == VisionTextEngine {
    var executionCapability: TextExecutionCapability { implementation.executionCapability }

    init(configuration: QwenVLMConfiguration,
         observer: @escaping @Sendable (MLXLifecycleEvent) async -> Void = { _ in }) throws {
        let engine = try VisionTextEngine(configuration: configuration, observer: observer)
        try self.init(implementation: engine, id: VisionTextEngine.id, directory: configuration.artifactDirectory) { request, models in
            guard case .text(let input) = request.input else {
                throw InferenceFailure.unsupportedCapability(request.input.capability)
            }
            try engine.executionCapability.validate(input)
            let spec = try Self.textDeclaration(for: request.model, in: models)
            var ports: [String: [EngineInputValue]] = [:]
            if let messages = input.messages {
                ports["messages"] = messages.map(EngineInputValue.message)
            } else {
                ports["prompt"] = [.text(input.prompt)]
                if let images = input.images { ports["images"] = images.map(EngineInputValue.image) }
                if let video = input.video { ports["videos"] = [.video(video)] }
            }
            if let tools = input.tools { ports["tools"] = tools.map(EngineInputValue.tool) }
            var fields = try NativeTextParameters.fields(for: input)
            if let options = input.thinking {
                if let enabled = options.enableThinking { fields["thinking"] = .flag(enabled) }
                if let effort = options.reasoningEffort { fields["reasoningEffort"] = .text(effort.rawValue) }
                if let preserve = options.preserveThinking { fields["preserveThinking"] = .flag(preserve) }
                if let budget = options.thinkingBudgetTokens { fields["thinkingBudget"] = .number(Decimal(budget)) }
            }
            if let visual = input.visualProcessing {
                if let min = visual.minimumPixels { fields["minimumPixels"] = .number(Decimal(min)) }
                if let max = visual.maximumPixels { fields["maximumPixels"] = .number(Decimal(max)) }
                fields["maximumVideoFrames"] = .number(Decimal(visual.maximumVideoFrames))
                fields["videoSamplingFPS"] = .number(Decimal(visual.videoSamplingFPS))
            }
            return try spec.invocation(for: .text, inputs: ports, parameters: fields,
                method: request.explicitLowMemoryMethod, outputDirectory: configuration.artifactDirectory)
        }
    }

    func checkInstallation(_ reference: ModelReference, against declaration: EngineDeclaration) async throws {
        guard declarations.contains(declaration), declaration.offered, declaration.revision == reference.revision else {
            throw InferenceFailure.inputIntegrityChanged("Changed registration")
        }
        _ = try await implementation.inspect(reference, residency: .full, declaration: declaration)
        _ = try QwenVLMModelInventory.validateModel(at: reference.directory, revision: declaration.revision)
    }

    static func validateModel(at directory: URL, revision: String? = nil) throws -> QwenVLMModelInventory {
        let spec = try textDeclaration(for: .init(directory: directory, revision: revision),
                                       in: catalog(id: VisionTextEngine.id).1)
        return try QwenVLMModelInventory.validateModel(at: directory, revision: spec.revision)
    }

    internal static func samplingParameters(for input: TextRequest, seed: UInt64) -> GenerateParameters {
        VisionTextEngine.samplingParameters(for: input, seed: seed)
    }
}

extension VisionTextEngine {
    func arguments(for job: EngineJob, mode: EngineResidency) throws -> InferenceRequest {
        let call = job.invocation
        let fields = NativeTextParameters(values: call.parameters)
        let ports = call.inputs
        let invalid = InferenceFailure.invalidRequest("Mismatched text ports or parameters")
        guard call.task == .text, Set(ports.keys).isSubset(of: ["prompt", "messages", "tools", "images", "videos"]),
              (ports["videos"]?.count ?? 0) <= 1, (ports["prompt"]?.count ?? 0) <= 1 else { throw invalid }
        let messages = try ports["messages"]?.map { item in
            guard case let .message(v) = item else { throw invalid }
            return v
        }
        let tools = try ports["tools"]?.map { item in
            guard case let .tool(v) = item else { throw invalid }
            return v
        }
        let images = try ports["images"]?.map { item in
            guard case let .image(v) = item else { throw invalid }
            return v
        }
        let video = try ports["videos"]?.first.map { item in
            guard case let .video(v) = item else { throw invalid }
            return v
        }
        let prompt = try ports["prompt"]?.first.map { item in
            guard case let .text(v) = item else { throw invalid }
            return v
        } ?? ""
        func flag(_ name: String) throws -> Bool? {
            guard let value = fields.values[name] else { return nil }
            guard case .flag(let v) = value else { throw invalid }
            return v
        }
        func string(_ name: String) throws -> String? {
            guard let value = fields.values[name] else { return nil }
            guard case .text(let v) = value else { throw invalid }
            return v
        }
        let thinking: TextThinkingOptions?
        if Set(fields.values.keys).isDisjoint(with: ["thinking","reasoningEffort","preserveThinking","thinkingBudget"]) {
            thinking = nil
        } else {
            let effort = try string("reasoningEffort").map { value in
                guard let result = TextReasoningEffort(rawValue: value) else { throw invalid }
                return result
            }
            thinking = try .init(enableThinking: flag("thinking"), reasoningEffort: effort,
                preserveThinking: flag("preserveThinking"), thinkingBudgetTokens: fields.int("thinkingBudget"))
        }
        let visual: TextVisualProcessing?
        if Set(fields.values.keys).isDisjoint(with: ["minimumPixels","maximumPixels","maximumVideoFrames","videoSamplingFPS"]) {
            visual = nil
        } else {
            visual = try .init(minimumPixels: fields.int("minimumPixels"), maximumPixels: fields.int("maximumPixels"),
                maximumVideoFrames: fields.int("maximumVideoFrames") ?? 64, videoSamplingFPS: fields.int("videoSamplingFPS") ?? 2)
        }
        let input = try fields.input(prompt: prompt, profile: executionCapability.profile, mode: mode,
            messages: messages, tools: tools, images: images, video: video, visual: visual,
            thinking: thinking, seed: call.seed, template: string("chatTemplate"))
        try executionCapability.validate(input)
        return .init(id: job.id, model: job.model, input: .text(input), memoryBudgetBytes: job.memoryBudgetBytes)
    }

    static func seal(_ model: ModelReference, _ spec: EngineDeclaration) throws -> ModelExecutionSeal {
        guard model.revision == spec.revision, spec.engine.id == id,
              let files = try LocalModelFileSet.resolve(model.revision),
              let policy = LocalModelFileSet.vlm[spec.revision],
              spec.engine.config == ["size": .string(policy.size), "bits": .int(Int64(policy.bits))],
              spec.memory == ["reserveBytes": 536870912, "retainedBytesPerPixel": 24,
                              "residentMarginBytes": 1073741824, "prefillTokens": 512],
              files.files == Dictionary(uniqueKeysWithValues: spec.files.map { ($0.path, $0.size) }) else {
            throw InferenceFailure.invalidRequest("Text and vision binding changed")
        }
        try files.validateRequired(in: model.directory)
        return try ModelExecutionSeal.capture(model, backend: descriptor, names: Array(files.files.keys))
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        let seal = try Self.seal(model, declaration)
        return EngineInspection(seal: seal.token, retainedBytes: declaration.files.reduce(0) { $0 + $1.size },
                                requiredFreeBytes: 0, needsCopy: false)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) async throws -> [EngineEstimate] {
        var result: [EngineEstimate] = []
        for mode in declaration.residency {
            let request = try arguments(for: job, mode: mode)
            let estimate = try await resources(request)
            result.append(.init(method: mode == .low ? .layered : nil, version: 1, resources: estimate))
        }
        return result
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No vision-language conversion step")
    }
}
