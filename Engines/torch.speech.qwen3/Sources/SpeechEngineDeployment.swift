#if DEBUG
import DCore
import DInference
import DMLXBackend
import DRuntime
import Foundation

extension SpeechEngine: EngineFactory {
    public static var engineID: String { descriptor.id }
    public static var package: EnginePackageLayout? {
        .init(directory: "SpeechEngine.dengine", kind: "speech", script: "provider/speech.py",
              model: "model.json", vendor: "provider", dependencies: ["provider/speech_core.py", "provider/d_audio_contract.py"])
    }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let engine = SpeechEngine(context)
        let host = try NativeEngineHost(implementation: engine, id: engineID, directory: context.artifacts,
            mode: .subprocess, defaultBudget: context.budget) { request, _ in
                throw InferenceFailure.unsupportedCapability(request.input.capability)
            }
        return [.init(host) { model, spec in
            _ = try await engine.inspect(model, residency: .full, declaration: spec)
            return model
        }]
    }
}

/// Development-only signed declaration. No external Python fallback and no deployment in 1.0.
public actor SpeechEngine: ModelEngine {
    private static let descriptor = BackendDescriptor(id: "torch.speech.qwen3", version: "1", capabilities: [.audioGeneration])
    private static let changed = InferenceFailure.inputIntegrityChanged("Speech installation changed")
    private let context: EngineLaunch

    init(_ context: EngineLaunch) { self.context = context }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration spec: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(context.artifacts, model: model.directory)
        guard context.models.contains(spec), residency == .full, spec.residency == [.full],
              spec.engine.id == Self.engineID, spec.executionRevision == model.revision,
              spec.memory == ["baseBytes": 2_498_383_610, "workspaceBytes": 4_294_967_296],
              spec.engine.config == ["maxTokens": .int(1024), "maxFrames": .int(8192)] else { throw Self.changed }
        let seal = try ModelExecutionSeal.capture(model, backend: Self.descriptor, names: spec.files.map(\.path))
        return EngineInspection(seal: seal.token, retainedBytes: 2_498_383_610, requiredFreeBytes: 0, needsCopy: false)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No preparation step")
    }

    public func estimate(_ job: EngineJob, declaration spec: EngineDeclaration) throws -> [EngineEstimate] {
        let call = job.invocation
        guard call.task == .speech, call.modelID == spec.id, call.seed != nil,
              call.inputs["text"]?.count == 1, case .text(let text) = call.inputs["text"]?.first,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              try inspect(job.model, residency: call.residency, declaration: spec).seal == job.seal else {
            throw Self.changed
        }
        return [.init(method: nil, version: 1, resources: .init(peakBytes: 2_498_383_610 + 4_294_967_296))]
    }

    public func run(_ job: EngineJob, declaration spec: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        guard spec.offered, let resources = context.resources, resources.package == Self.package,
              job.model.installationID != nil, let plan = try estimate(job, declaration: spec).first,
              plan.resources.peakBytes <= job.memoryBudgetBytes else { throw Self.changed }
        _ = try job.invocation.reservedTaskName(under: context.artifacts, owner: job.id)
        try resources.confirmUnchanged()
        let process = try SubprocessModelEngine(interpreter: resources.pythonExecutable,
            host: SubprocessModelEngine.signedHost(), implementation: resources.providerScript,
            workspace: context.artifacts, environment: ["HF_HUB_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false"],
            timeout: 3600)
        let result = try await process.run(job, declaration: spec, emit: emit)
        try resources.confirmUnchanged()
        guard try inspect(job.model, residency: .full, declaration: spec).seal == job.seal,
              let audio = result.artifacts.first else { throw Self.changed }
        _ = try AudioFileSystem.regularFile(audio.url, label: "Speech WAV", maximumBytes: 64 << 20)
        try Task.checkCancellation()
        try await emit(.artifact(audio))
        return result
    }

    public func release() async {}
}
#endif
