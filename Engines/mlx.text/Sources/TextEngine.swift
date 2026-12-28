import DMLXBackend
import DInference
import Foundation
import MLX
import MLXLLM
import MLXLMCommon

/// A local-only, per-run Qwen2 backend. One instance belongs to one InferenceRuntime.
/// The runtime owns cancellation and calls release after execute has completely drained.
public actor TextEngine: ModelEngine {
    static let id = "mlx.text"
    static let descriptor = BackendDescriptor(
        id: id, version: "1", capabilities: [.textGeneration])
    public nonisolated let executionCapability: TextExecutionCapability

    private let nextSeed: @Sendable () -> UInt64
    let configuration: MLXBackendConfiguration
    private let observer: @Sendable (MLXLifecycleEvent) async -> Void
    private var container: ModelContainer?
    private var lease: UUID?
    private var runID: UUID?
    private var previousCacheLimit: Int?
    private var executing = false
    private var releasing = false

    init(configuration: MLXBackendConfiguration,
         nextSeed: @escaping @Sendable () -> UInt64 = { UInt64.random(in: .min ... .max) },
         observer: @escaping @Sendable (MLXLifecycleEvent) async -> Void = { _ in }) throws {
        guard (1...32768).contains(configuration.maximumPromptTokens),
              (1...8192).contains(configuration.maximumOutputTokens),
              (0...1024 * 1024 * 1024).contains(configuration.cacheLimitBytes) else {
            throw InferenceFailure.invalidRequest("Invalid MLX backend limits.")
        }
        executionCapability = TextExecutionCapability(
            maximumPromptTokens: configuration.maximumPromptTokens,
            maximumOutputTokens: configuration.maximumOutputTokens)
        self.configuration = configuration
        self.nextSeed = nextSeed
        self.observer = observer
    }

    public func run(_ job: EngineJob, declaration: EngineDeclaration, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        let request = try arguments(for: job, mode: job.invocation.residency)
        guard !executing, lease == nil else {
            throw InferenceFailure.backendFailed("Backend execution requires release of the preceding run.")
        }
        executing = true
        defer { executing = false }
        try Task.checkCancellation()
        let inventory = try LocalModelInventory.inspect(
            request, capability: executionCapability,
            cacheLimitBytes: configuration.cacheLimitBytes)
        guard case .text(let input) = request.input else {
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        let layered = input.loadingStrategy == .ssdLayered
        guard let files = inventory.fileSet, declaration.revision == job.model.revision else {
            throw InferenceFailure.invalidRequest("Text model file identity")
        }
        let selectedModel = request.model, selectedNames = Array(files.files.keys)
        let confirm: @Sendable () throws -> Void = {
            if try ModelExecutionSeal.capture(selectedModel, backend: Self.descriptor,
                names: selectedNames).token != job.seal {
                throw InferenceFailure.inputIntegrityChanged("Text model changed during execution.")
            }
        }
        try confirm()
        let token = UUID()
        try await MLXExecutionLease.shared.acquire(token)
        lease = token
        runID = request.id
        previousCacheLimit = Memory.cacheLimit
        Memory.cacheLimit = configuration.cacheLimitBytes
        Memory.peakMemory = 0
        let observer = self.observer
        let result: InferenceResult
        do {
            try Task.checkCancellation()
            await observer(MLXLifecycleEvent(runID: request.id, phase: .loading))
            try Task.checkCancellation()
            // .directory follows the upstream local tokenizer and weight paths, with no Hub download.
            // Model initialization and stochastic sampling use a per-run RNG state.
            // The vendored MLX core separately fixes lazy-array assignment ownership;
            // per-run RNG isolation is not a substitute for that core lifetime fix.
            let randomSeed = nextSeed()
            let randomState = MLXRandom.RandomState(seed: randomSeed)
            let factory = LLMModelFactory(typeRegistry: LLMTypeRegistry.shared, modelRegistry: LLMRegistry.shared,
                                fileSelection: files.selection, layeredQwen2: layered, admissionValidator: confirm)
            let loaded = try await withRandomState(randomState) {
                try await factory.loadContainer(
                    from: inventory.directory, using: LocalTokenizerLoader(fileSet: inventory.fileSet))
            }
            try confirm()
            container = loaded
            await observer(MLXLifecycleEvent(runID: request.id, phase: .loaded))
            try Task.checkCancellation()
            result = try await withRandomState(randomState) {
                try await loaded.perform { (context: ModelContext) in
                    let prepared = try await context.processor.prepare(input: UserInput(prompt: input.prompt))
                    try Task.checkCancellation()
                    let promptTokens = prepared.text.tokens.size
                    guard promptTokens <= inventory.maximumPromptTokens,
                          promptTokens + input.maxTokens <= inventory.contextLimit else {
                        throw InferenceFailure.invalidRequest("Tokenized prompt exceeds the model/backend context limit.")
                    }
                    let parameters = GenerateParameters(maxTokens: input.maxTokens,
                                                        temperature: input.temperature, topP: input.topP,
                                                        topK: input.topK ?? 0, minP: input.minP ?? 0,
                                                        repetitionPenalty: input.repetitionPenalty,
                                                        presencePenalty: input.presencePenalty,
                                                        presenceContextSize: input.maxTokens,
                                                        presenceIncludesPrompt: false,
                                                        normalizedTopKFirst: (input.topK ?? 0) > 0,
                                                        seed: randomSeed)
                    await observer(MLXLifecycleEvent(runID: request.id, phase: .generating))
                    try Task.checkCancellation()
                    // This initializer can synchronously prefill. Cancellation is cooperative;
                    // bounded context and measurement are necessary, not a promise of instant interruption.
                    guard let throwingModel = context.model as? any ThrowingLanguageModel else {
                        throw InferenceFailure.backendFailed("Qwen2 model lacks throwing execution support.")
                    }
                    let iterator = try TokenIterator(throwingInput: prepared, model: throwingModel, parameters: parameters)
                    // Keep the upstream token loop/task ownership, but avoid its Character-count
                    // detokenizer (2.30.6), which drops combining scalars and ZWJ sequences.
                    let (stream, generationTask) = MLXLMCommon.generateThrowingTokenTask(
                        promptTokenCount: promptTokens, modelConfiguration: context.configuration,
                        tokenizer: context.tokenizer, iterator: iterator)
                    return try await withTaskCancellationHandler {
                        do {
                            var completion: GenerateCompletionInfo?
                            var answer = ""
                            var tokens = [Int]()
                            var decoder = IncrementalTextDecoder()
                            let toolCalls = ToolCallProcessor(format: context.configuration.toolCallFormat ?? .json)
                            for try await item in stream {
                                try Task.checkCancellation()
                                switch item {
                                case .token(let token):
                                    tokens.append(token)
                                    if let delta = try decoder.consume(context.tokenizer.decode(tokenIds: tokens)),
                                       let text = toolCalls.processChunk(delta), !text.isEmpty {
                                        answer += text
                                        try await emit(.textDelta(text))
                                    }
                                    if !toolCalls.toolCalls.isEmpty {
                                        throw InferenceFailure.backendFailed("Tool calls are not supported by this text-only backend.")
                                    }
                                case .info(let info): completion = info
                                }
                            }
                            await generationTask.value
                            try Task.checkCancellation()
                            guard let completion else {
                                throw InferenceFailure.backendFailed("Generation ended without completion information.")
                            }
                            if let delta = try decoder.consume(context.tokenizer.decode(tokenIds: tokens), final: true),
                               let text = toolCalls.processChunk(delta), !text.isEmpty {
                                answer += text
                                try await emit(.textDelta(text))
                            }
                            if let trailing = toolCalls.processEOS(returnBufferedText: true), !trailing.isEmpty {
                                answer += trailing
                                try await emit(.textDelta(trailing))
                            }
                            if !toolCalls.toolCalls.isEmpty {
                                throw InferenceFailure.backendFailed("Tool calls are not supported by this text-only backend.")
                            }
                            let stopReason = try GenerationTermination.resolve(
                                completion, requestedTokens: input.maxTokens,
                                taskWasCancelled: Task.isCancelled || generationTask.isCancelled)
                            return InferenceResult(metadata: [
                                "promptTokens": String(completion.promptTokenCount),
                                "generationTokens": String(completion.generationTokenCount),
                                "promptSeconds": String(completion.promptTime),
                                "generationSeconds": String(completion.generateTime),
                                "stopReason": stopReason,
                                "upstreamStopReason": String(describing: completion.stopReason),
                                "modelRevision": request.model.revision ?? "unrecorded",
                                "randomSeed": String(randomSeed),
                                "weightBytes": String(inventory.weightBytes),
                                "loadingStrategy": layered ? "ssdLayered" : "resident",
                                "estimatedPeakBytes": String(inventory.estimatedPeakBytes),
                                "executionProfileIdentifier": inventory.profile.identifier,
                                "executionProfileRevision": String(inventory.profile.revision),
                                "maximumPromptTokens": String(inventory.maximumPromptTokens),
                                "maximumOutputTokens": String(input.maxTokens),
                            ], textResponse: TextResponse(rawText: answer, finalText: answer,
                                finishReason: TextFinishReason(rawValue: stopReason) ?? .incomplete))
                        } catch {
                            generationTask.cancel()
                            await generationTask.value
                            throw error
                        }
                    } onCancel: {
                        generationTask.cancel()
                    }
                }
            }
        } catch {
            // Includes preparation and partially completed loads, before a task handle exists.
            Self.synchronize()
            await observer(MLXLifecycleEvent(runID: request.id, phase: .drained))
            throw error
        }
        Self.synchronize()
        await observer(MLXLifecycleEvent(runID: request.id, phase: .drained))
        try Task.checkCancellation()
        return result
    }

    public func release() async {
        // Sharing one instance between runtimes violates InferenceBackend's ownership contract.
        // In that misuse case, never destroy resources still used by the first execution.
        guard !executing, !releasing, let token = lease else { return }
        // Calls are serialized by the runtime. Also ignore accidental observer reentry,
        // so duplicate cleanup cannot erase ownership while the first call is suspended.
        releasing = true
        defer { releasing = false }
        container = nil
        Self.synchronize()
        Memory.clearCache()
        if let previousCacheLimit { Memory.cacheLimit = previousCacheLimit }
        previousCacheLimit = nil
        if let runID { await observer(MLXLifecycleEvent(runID: runID, phase: .released)) }
        runID = nil
        lease = nil
        await MLXExecutionLease.shared.relinquish(token)
    }

    private static func synchronize() {
        Stream.gpu.synchronize()
        Stream.cpu.synchronize()
    }
}
