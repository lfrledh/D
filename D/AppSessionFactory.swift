import DInference
import DMLXBackend
import DRuntime
import DWorkbench
import Foundation
import UI

/// The application is the only layer that chooses a concrete compute backend.
enum AppSessionFactory {
    nonisolated static func makeSession(artifactDirectory: URL,
        packages: [String: EngineResources] = [:],
        modelLibrary: ModelLibrary? = nil, lowMemoryDecisions: LowMemoryDecisionStore? = nil,
        shared: InferenceRuntime? = nil, stages: BackendStageMonitor = BackendStageMonitor()) async throws -> WorkbenchSession {
        let memoryBudgetBytes = ResourceBudgetPolicy().inferenceBudgetBytes(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
        let modules = try AppModelModules.assemble(artifactDirectory: artifactDirectory, stages: stages,
            packages: packages, budget: memoryBudgetBytes)
        var modelAdapters = modules.adapters
        var backends = modules.backends
        var optionalModules = try AppModelModules.available(CompiledImageRegistration.all, from: AppModelModules.factories,
            reserved: Set(backends.map { $0.descriptor.id }), artifactDirectory: artifactDirectory) { key, error in
                NSLog("D image module %@ unavailable (code %d)", key, (error as NSError).code)
            }
        optionalModules += try AppModelModules.availableText(CompiledTextRegistration.all,
            from: AppModelModules.textFactories,
            reserved: Set(backends.map { $0.descriptor.id } + optionalModules.map { $0.backend.descriptor.id }),
            artifactDirectory: artifactDirectory) { key, error in
                NSLog("D text module %@ unavailable (code %d)", key, (error as NSError).code)
            }
        let installed = optionalModules
        backends += optionalModules.map(\.backend)
        modelAdapters += optionalModules.flatMap(\.adapters)
        let decideLowMemory: (@Sendable (LowMemoryProposal) async throws -> LowMemoryDecision)?
        if let owner = lowMemoryDecisions {
            decideLowMemory = { proposal in try await owner.decide(proposal) }
        } else {
            decideLowMemory = nil
        }
        let prepareModelFiles: (@Sendable (InferenceRequest, UUID) async throws -> PreparedInferenceModel?)?
        if let library = modelLibrary, let owner = lowMemoryDecisions {
            await MainActor.run {
                owner.configureFileLocation = { url, proposal in try await library.configureFilePreparationLocation(url, proposal: proposal) }
            }
            prepareModelFiles = { request, token in
                guard var proposal = try await library.modelFilePreparation(for: request, entryToken: token) else { return nil }
                if !proposal.alreadyAuthorized {
                    guard let accepted = try await owner.decideFileCopy(proposal) else { throw CancellationError() }
                    proposal = accepted
                }
                try Task.checkCancellation()
                let lease = try await library.prepareModelFiles(proposal)
                do {
                    guard let preparation = try await library.preparationIdentity(for: lease), !preparation.isEmpty else {
                        throw InferenceFailure.inputIntegrityChanged("Missing prepared installation identity")
                    }
                    try Task.checkCancellation()
                    return PreparedInferenceModel(reference: lease.reference, preparationIdentity: preparation,
                                                  release: { await library.release(lease) })
                } catch {
                    await library.release(lease)
                    throw error
                }
            }
        } else { prepareModelFiles = nil }
        let runtime = try shared ?? InferenceRuntime(
            backends: backends,
            configuration: try RuntimeConfiguration(memoryBudgetBytes: memoryBudgetBytes,
                                                    maximumQueuedRuns: 8, allowsRequestBudgetIncrease: true),
            decideLowMemory: decideLowMemory, prepareModelFiles: prepareModelFiles)
        let scope = try await shared?.workspace(backends: backends)
        let execution: any InferenceEngine = scope.map { $0 as any InferenceEngine } ?? runtime
        var result = WorkbenchSession(
            engine: modelLibrary.map { ModelLibraryInferenceEngine(base: execution, library: $0) as any InferenceEngine } ?? execution,
            backendID: modules.image?.id ?? "unavailable",
            status: {
                let snapshot = await runtime.snapshot()
                let stage = await stages.current(runID: snapshot.activeRunID)
                let state = jobState(snapshot.phase, stage: stage)
                return WorkbenchRuntimeStatus(activeRunID: snapshot.activeRunID,
                                              phase: phaseTitle(snapshot.phase, stage: stage),
                                              queuedRunIDs: snapshot.queuedRunIDs,
                                              state: state, phaseCode: phaseCode(snapshot.phase, stage: stage),
                                              lowMemoryMethod: snapshot.lowMemoryMethod, admittedUptime: snapshot.admittedUptime)
            },
            shutdown: {
                if let scope { try? await scope.finish() }
                else { await runtime.shutdown() }
            },
            cleanup: {
                try await scope?.finish()
                var failure: (any Error)?
                do { try await modules.cleanup() } catch { failure = error }
                for module in installed {
                    do { try await module.cleanup() } catch { failure = failure ?? error }
                }
                if let failure { throw failure }
            },
            validateModel: { directory in
                guard let image = modules.image else { throw InferenceFailure.unknownBackend("image") }
                _ = try await image.validate(directory)
            }, textBackendID: modules.text?.id, validateTextModel: modules.text?.validate,
            previewTextTemplate: modules.textPreview,
            audioBackendID: modules.audio?.id, validateAudioModel: modules.audio?.validate,
            musicBackendID: modules.music?.id, validateMusicModel: modules.music?.validate,
            imageCapability: modules.image?.capability ?? .verified512, textCapability: modules.text?.capability,
            audioCapability: modules.audio?.capability, musicCapability: modules.music?.capability,
            videoBackendID: modules.video?.id, validateVideoModel: modules.video?.validate,
            videoCapability: modules.video?.capability, videoAdapters: modules.videoAdapters,
            modelAdapters: modelAdapters, mediaBindings: modules.mediaBindings, defaultMemoryBudgetBytes: memoryBudgetBytes,
            pitchBackendID: modules.pitchID, lowMemoryDecisions: lowMemoryDecisions)
        if scope != nil {
            // ImageArtifactTransaction issues the authenticated file receipt.
            // External providers also create request and result files for which
            // we must not infer private deletion authority from paths.
            result.privateOutputTasks = [.image]
        }
        if shared == nil {
            result.temporaryFactory = { directory in
                try await makeSession(artifactDirectory: directory, packages: packages,
                    modelLibrary: modelLibrary, lowMemoryDecisions: lowMemoryDecisions,
                    shared: runtime, stages: stages)
            }
        }
        return result
    }

    nonisolated private static func jobState(_ phase: RuntimeSnapshot.Phase?,
                                             stage: MLXLifecycleEvent.Phase?) -> JobState? {
        switch phase {
        case .preparing, .awaitingLowMemoryDecision: .preparing
        case .running:
            switch stage {
            case .verifying, .tokenizing, .loading, .loadingTextEncoder, .textEncoderLoaded: .preparing
            case .drained, .released: .releasing
            default: .generating
            }
        case .cancelling: .cancelling
        case .releasing: .releasing
        case nil: nil
        }
    }

    nonisolated private static func phaseCode(_ phase: RuntimeSnapshot.Phase?, stage: MLXLifecycleEvent.Phase?) -> String? {
        switch phase {
        case .preparing: "preparing"
        case .awaitingLowMemoryDecision: "awaitingLowMemoryDecision"
        case .running:
            switch stage {
            case .verifying: "verifyingModel"
            case .tokenizing: "tokenizing"
            case .loading: "loadingModel"
            case .loadingTextEncoder: "loadingTextEncoder"
            case .loaded: "preparingContext"
            case .textEncoderLoaded, .encoding: "encodingPrompt"
            case .encoded, .loadingTransformer: "loadingTransformer"
            case .generating: "generatingRaw"
            case .transformerLoaded, .denoising: "denoising"
            case .loadingVAE, .vaeLoaded: "loadingVAE"
            case .decoding: "decoding"
            case .decoded, .publishing: "publishing"
            case .drained, .released: "releasing"
            case nil: "running"
            }
        case .cancelling: "cancelling"
        case .releasing: "releasing"
        case nil: nil
        }
    }

    nonisolated private static func phaseTitle(_ phase: RuntimeSnapshot.Phase?,
                                               stage: MLXLifecycleEvent.Phase?) -> String? {
        switch phase {
        case .preparing: "正在准备"
        case .awaitingLowMemoryDecision: "Awaiting approval for low-memory execution"
        case .running:
            switch stage {
            case .verifying: "正在校验模型完整性"
            case .tokenizing: "正在处理提示词"
            case .loading: "Loading model / 正在加载模型"
            case .loadingTextEncoder: "正在加载文本编码器"
            case .loaded: "Preparing context / 正在准备上下文"
            case .textEncoderLoaded, .encoding: "正在编码提示词"
            case .encoded, .loadingTransformer: "正在加载图像模型"
            case .generating: "Generating raw model output / 正在生成原始模型输出"
            case .transformerLoaded, .denoising: "正在生成图像"
            case .loadingVAE, .vaeLoaded: "正在加载图像解码器"
            case .decoding: "正在解码图像"
            case .decoded, .publishing: "正在写入图像文件"
            case .drained, .released: "正在释放计算资源"
            case nil: "正在执行推理"
            }
        case .cancelling: "正在取消"
        case .releasing: "正在释放资源"
        case nil: nil
        }
    }
}

/// A single latest event is enough; old task stages cannot label a new active task.
actor BackendStageMonitor {
    private var latest: MLXLifecycleEvent?

    func record(_ event: MLXLifecycleEvent) { latest = event }

    func current(runID: UUID?) -> MLXLifecycleEvent.Phase? {
        guard let runID, latest?.runID == runID else { return nil }
        return latest?.phase
    }
}
