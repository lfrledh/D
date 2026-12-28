import DMLXBackend
import Foundation
import DInference

public typealias MLXTextBackend = NativeEngineHost<TextEngine>

public extension NativeEngineHost where Implementation == TextEngine {
    var executionCapability: TextExecutionCapability { implementation.executionCapability }

    init(configuration: MLXBackendConfiguration = .init(),
         observer: @escaping @Sendable (MLXLifecycleEvent) async -> Void = { _ in }) throws {
        try self.init(engine: TextEngine(configuration: configuration, observer: observer))
    }

    internal init(engine: TextEngine) throws {
        // Text has no file outputs. No directory is created or opened.
        let directory = FileManager.default.temporaryDirectory
        try self.init(implementation: engine, id: TextEngine.id, directory: directory) { request, models in
            guard case .text(let input) = request.input else {
                throw InferenceFailure.unsupportedCapability(request.input.capability)
            }
            try engine.executionCapability.validate(input)
            let spec = try Self.textDeclaration(for: request.model, in: models)
            return try spec.invocation(for: .text, inputs: ["prompt": [.text(input.prompt)]],
                parameters: NativeTextParameters.fields(for: input), method: request.explicitLowMemoryMethod,
                outputDirectory: directory)
        }
    }
}

extension TextEngine {
    func arguments(for job: EngineJob, mode: EngineResidency) throws -> InferenceRequest {
        let call = job.invocation
        guard call.task == .text, call.inputs.count == 1, let prompts = call.inputs["prompt"],
              prompts.count == 1, case .text(let prompt) = prompts[0], call.seed == nil else {
            throw InferenceFailure.invalidRequest("Expected a single prompt.")
        }
        let input = try NativeTextParameters(values: call.parameters).input(
            prompt: prompt, profile: executionCapability.profile, mode: mode)
        try executionCapability.validate(input)
        return InferenceRequest(id: job.id, model: job.model, input: .text(input), memoryBudgetBytes: job.memoryBudgetBytes)
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        guard model.revision == declaration.revision, declaration.engine.id == Self.id,
              declaration.engine.config == ["bits": .int(4), "groupSize": .int(64), "profile": .string(executionCapability.profile.identifier)],
              declaration.memory == ["baseBytes": 536870912, "kvElementBytes": 4, "prefillTokens": 512],
              let files = try LocalModelFileSet.resolve(model.revision),
              files.files == Dictionary(uniqueKeysWithValues: declaration.files.map { ($0.path, $0.size) }) else {
            throw InferenceFailure.invalidRequest("Text binding changed")
        }
        try files.validateRequired(in: model.directory)
        let seal = try ModelExecutionSeal.capture(model, backend: Self.descriptor, names: Array(files.files.keys))
        return .init(seal: seal.token, retainedBytes: files.files.values.reduce(0, +), requiredFreeBytes: 0, needsCopy: false)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        try declaration.residency.map { mode in
            let request = try arguments(for: job, mode: mode)
            let inventory = try LocalModelInventory.inspect(request, capability: executionCapability,
                cacheLimitBytes: configuration.cacheLimitBytes)
            return EngineEstimate(method: mode == .low ? .layered : nil, version: 1,
                                  resources: .init(peakBytes: inventory.estimatedPeakBytes))
        }
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No text conversion step")
    }
}
