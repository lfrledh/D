import DInference
import DMLXBackend
import DRuntime
import DWorkbench
import Foundation
import UI

/// The application is the only layer that chooses a concrete compute backend.
enum AppSessionFactory {
    nonisolated static func makeSession(artifactDirectory: URL,
        bundledAudioEngine: BundledAudioEngine? = nil,
        bundledMusicEngine: BundledAudioEngine? = nil,
        audioAccessRoot: URL? = nil,
        bundledVideoEngine: BundledAudioEngine? = nil, videoAccessRoot: URL? = nil,
        bundledPitchEngine: BundledAudioEngine? = nil,
        bundledExternalVideoEngine: BundledAudioEngine? = nil, bundledACEEngine: BundledAudioEngine? = nil,
        modelLibrary: ModelLibrary? = nil, lowMemoryDecisions: LowMemoryDecisionStore? = nil) async throws -> WorkbenchSession {
        let stages = BackendStageMonitor()
        let modules = try AppModelModules.assemble(artifactDirectory: artifactDirectory, stages: stages)
        let backend = modules.primaryImage
        let textBackend = modules.primaryText
        var modelAdapters = modules.adapters

        let aceBackend: ExternalACEBackend?
        if let engine = bundledACEEngine, let accessRoot = audioAccessRoot {
            let implementation = try ExternalACEBackend(configuration: .init(
                pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                vendorDirectory: engine.vendorDirectory, modelManifest: engine.modelManifest,
                artifactDirectory: artifactDirectory, accessBootstrapRoot: accessRoot,
                confirmDeployment: { try engine.confirmUnchanged() }))
            aceBackend = implementation
            modelAdapters.append(.init(kind: .music, modelRevision: "d06de46b4622f781cf07f4a013a67d591ca52819",
                operationID: WorkflowModelRoutes.ace, title: "ACE-Step 1.5 XL SFT · MLX F32 / no-LM",
                backendID: implementation.descriptor.id, validateModel: { try await implementation.validateModel(at: $0) }))
        } else { aceBackend = nil }
        let audioBackend: MLXAudioBackend?
        if let engine = bundledAudioEngine, let accessRoot = audioAccessRoot {
            audioBackend = try MLXAudioBackend(configuration: .init(
                pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                vendorDirectory: engine.vendorDirectory, modelManifest: engine.modelManifest,
                artifactDirectory: artifactDirectory, profile: .smMusic,
                accessBootstrapRoot: accessRoot,
                confirmDeployment: { try engine.confirmUnchanged() }))
        } else { audioBackend = try makeAudioBackend(artifactDirectory: artifactDirectory) }
        let musicBackend: MLXMRT2Backend?
        if let engine = bundledMusicEngine, let accessRoot = audioAccessRoot {
            musicBackend = try MLXMRT2Backend(configuration: .init(
                pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                vendorDirectory: engine.vendorDirectory, modelManifest: engine.modelManifest,
                artifactDirectory: artifactDirectory, accessBootstrapRoot: accessRoot,
                confirmDeployment: { try engine.confirmUnchanged() }))
        } else { musicBackend = nil }
        let memoryBudgetBytes = ResourceBudgetPolicy().inferenceBudgetBytes(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
        let videoBackend: MLXVideoBackend?
        if let engine = bundledVideoEngine,
           let accessRoot = videoAccessRoot {
            videoBackend = try MLXVideoBackend(configuration: .init(
                pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                artifactDirectory: artifactDirectory,
                memoryLimitBytes: memoryBudgetBytes, accessBootstrapRoot: accessRoot,
                confirmDeployment: { try engine.confirmUnchanged() }))
        } else { videoBackend = nil }
        var externalVideoBackends: [ExternalVideoBackend] = []
        var videoAdapters: [WorkflowVideoAdapter] = []
        if let engine = bundledExternalVideoEngine, let accessRoot = videoAccessRoot {
            for profile in ExternalVideoExecutionProfile.allCases {
                let implementation = try ExternalVideoBackend(configuration: .init(profile: profile,
                    pythonExecutable: engine.pythonExecutable, providerScript: engine.providerScript,
                    h3Executable: profile == .h3BF16Full ? engine.externalVideoTool("h3") : nil,
                    h3Shader: profile == .h3BF16Full ? engine.externalVideoTool("h3_shaders.metal") : nil, artifactDirectory: artifactDirectory,
                    accessBootstrapRoot: accessRoot, timeoutSeconds: 43_200,
                    confirmDeployment: { try engine.confirmUnchanged() }))
                externalVideoBackends.append(implementation)
                videoAdapters.append(.init(profile: profile, validateModel: { try await implementation.validateModel(at: $0) }))
            }
        }
        var pitchBackend: PitchAnalysisBackend?
        let pitchReference: ModelReference? = nil
        if let engine = bundledPitchEngine {
            do {
                try engine.confirmUnchanged()
                pitchBackend = try PitchAnalysisBackend(configuration: .init(pythonExecutable: engine.pythonExecutable,
                    providerScript: engine.providerScript, bundledCore: engine.vendorDirectory.appendingPathComponent("core.py"),
                    artifactDirectory: artifactDirectory, accessBootstrapRoot: audioAccessRoot))
                modelAdapters.append(.init(kind: .pitch, modelRevision: PitchAnalysisRequest.modelSHA256,
                    operationID: "d.music.pitch", title: "SwiftF0 0.1.2 · CPU", backendID: "cpu.pitch.swift-f0",
                    validateModel: { directory in
                        try engine.confirmUnchanged()
                        return try PitchAnalysisBackend.validateModel(at: directory)
                    }))
            } catch is CancellationError { throw CancellationError() }
            catch {
                // The user may have updated the bundle between bootstrap and opening
                // another project. Never publish the adapter for a rejected engine.
                NSLog("D pitch backend unavailable after validation (code %d)", (error as NSError).code)
            }
        }
        var backends = modules.backends
        if let pitchBackend { backends.append(pitchBackend) }
        if let videoBackend { backends.append(videoBackend) }
        backends.append(contentsOf: externalVideoBackends)
        if let musicBackend { backends.append(musicBackend) }
        if let aceBackend { backends.append(aceBackend) }
        if let audioBackend { backends.append(audioBackend) }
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
        let runtime = try InferenceRuntime(
            backends: backends,
            configuration: try RuntimeConfiguration(memoryBudgetBytes: memoryBudgetBytes,
                                                    maximumQueuedRuns: 8, allowsRequestBudgetIncrease: true),
            decideLowMemory: decideLowMemory, prepareModelFiles: prepareModelFiles)
        let validateAudioModel: (@Sendable (URL) async throws -> ModelReference)?
        if let audioBackend {
            validateAudioModel = { directory in
                let reference = ModelReference(directory: directory,
                    revision: AudioBackendConfiguration.registeredModelRevision)
                let request = AudioRequest(operation: .generate, prompt: "Model registration",
                                           durationSeconds: 6, seed: 42, steps: 8)
                _ = try await audioBackend.estimate(InferenceRequest.freeze(model: reference, input: .audio(request)))
                return reference
            }
        } else {
            validateAudioModel = nil
        }
        let validateMusicModel: (@Sendable (URL) async throws -> ModelReference)?
        if let musicBackend {
            validateMusicModel = { directory in
                let reference = ModelReference(directory: directory, revision: MRT2BackendConfiguration.registeredModelRevision)
                let audio = AudioRequest(prompt: "Model registration", seed: 42,
                                         noteSequence: .init(durationFrames: 100, notes: nil))
                _ = try await musicBackend.inspectForRegistration(InferenceRequest.freeze(model: reference, input: .audio(audio)))
                return reference
            }
        } else { validateMusicModel = nil }
        let validateVideoModel: (@Sendable (URL) async throws -> ModelReference)?
        if let videoBackend {
            validateVideoModel = { directory in
                let reference = ModelReference(directory: directory, revision: VideoBackendConfiguration.revision)
                let video = try VideoCreationDraft(prompt: "Model registration").makeRequest()
                _ = try await videoBackend.estimate(InferenceRequest.freeze(model: reference, input: .video(video)))
                return reference
            }
        } else { validateVideoModel = nil }
        return WorkbenchSession(
            engine: modelLibrary.map { ModelLibraryInferenceEngine(base: runtime, library: $0) as any InferenceEngine } ?? runtime,
            backendID: backend.descriptor.id,
            status: {
                let snapshot = await runtime.snapshot()
                let stage = await stages.current(runID: snapshot.activeRunID)
                let state = jobState(snapshot.phase, stage: stage)
                return WorkbenchRuntimeStatus(activeRunID: snapshot.activeRunID,
                                              phase: phaseTitle(snapshot.phase, stage: stage),
                                              queuedRunIDs: snapshot.queuedRunIDs,
                                              state: state, phaseCode: phaseCode(snapshot.phase, stage: stage),
                                              lowMemoryMethod: snapshot.lowMemoryMethod)
            },
            shutdown: { await runtime.shutdown() },
            cleanup: {
                var failure: (any Error)?
                do { try await modules.cleanup() } catch { failure = error }
                for module in installed {
                    do { try await module.cleanup() } catch { failure = failure ?? error }
                }
                if let failure { throw failure }
            },
            validateModel: { directory in
                // Registration checks layout and configuration without loading weights.
                // Actual execution still verifies the complete fixed model SHA-256 manifest.
                let request = try InferenceRequest.freeze(model: ModelReference(directory: directory), input: .image(
                    ImageModelProfile.flux2Klein.request(prompt: "Model registration", seed: 0)))
                _ = try await backend.inspectForRegistration(request)
            }, textBackendID: textBackend.descriptor.id, validateTextModel: { directory in
                let reference = try await TextModelProfiles.verify(at: directory)
                guard let revision = reference.revision, WorkbenchModelAvailability.offers(configurationIdentity: "text:" + revision) else {
                    throw DIssue("This model is unavailable.", code: "model.availability.notInThisVersion")
                }
                _ = try await textBackend.inspectForRegistration(InferenceRequest.freeze(model: reference, input: .text(TextRequest(prompt: "Registration", maxTokens: 256,
                    execution: .init(profile: textBackend.executionCapability.profile, maximumPromptTokens: 2048)))))
                return reference
            }, previewTextTemplate: { model, request in
                try await ChatTemplatePreviewProvider.preview(model: model, request: request)
            }, audioBackendID: audioBackend?.descriptor.id,
            validateAudioModel: validateAudioModel, musicBackendID: musicBackend?.descriptor.id,
            validateMusicModel: validateMusicModel,
            imageCapability: backend.executionCapability, textCapability: textBackend.executionCapability,
            audioCapability: audioBackend?.executionCapability, musicCapability: musicBackend?.executionCapability,
            videoBackendID: videoBackend?.descriptor.id, validateVideoModel: validateVideoModel,
            videoCapability: videoBackend?.executionCapability, videoAdapters: videoAdapters, modelAdapters: modelAdapters, defaultMemoryBudgetBytes: memoryBudgetBytes,
            pitchBackendID: pitchBackend?.descriptor.id, pitchModel: pitchReference, lowMemoryDecisions: lowMemoryDecisions)
    }

    /// Only an explicitly isolated development session can supply an existing local engine.
    /// This is not a shipping installer or an implicit license acceptance path.
    nonisolated private static func makeAudioBackend(artifactDirectory: URL) throws -> MLXAudioBackend? {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        guard AudioWorkbenchIsolation.isEnabled(environment: environment),
              let path = environment["D_AUDIO_BACKEND_CONFIGURATION"] else { return nil }
        struct HostAudioConfiguration: Decodable {
            let pythonExecutable: URL
            let providerScript: URL
            let vendorDirectory: URL
            let modelManifest: URL
            let profile: AudioBackendProfile
            let licenseAcknowledged: Bool? // Legacy config field; not a rights or execution gate.
        }
        let url = URL(fileURLWithPath: path)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 64 * 1024 + 1) ?? Data()
        guard data.count <= 64 * 1024 else {
            throw InferenceFailure.invalidRequest("Local audio engine configuration is too large.")
        }
        let host = try JSONDecoder().decode(HostAudioConfiguration.self, from: data)
        return try MLXAudioBackend(configuration: .init(pythonExecutable: host.pythonExecutable,
            providerScript: host.providerScript, vendorDirectory: host.vendorDirectory,
            modelManifest: host.modelManifest, artifactDirectory: artifactDirectory,
            profile: host.profile))
        #else
        return nil
        #endif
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
