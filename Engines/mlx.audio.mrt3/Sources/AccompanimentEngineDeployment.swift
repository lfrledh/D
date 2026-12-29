#if DEBUG
import DCore
import DInference
import DMLXBackend
import DRuntime
import Foundation

extension AccompanimentEngine: EngineFactory {
    public static var engineID: String { descriptor.id }
    public static var package: EnginePackageLayout? {
        .init(directory: "AccompanimentEngine.dengine", kind: "accompaniment", script: "provider/accompany.py",
              model: "model.json", vendor: "provider", dependencies: ["provider/d_mrt3_export.py", "provider/d_mrt2_export.py", "provider/d_audio_contract.py"])
    }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        let engine = AccompanimentEngine(context)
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
public actor AccompanimentEngine: ModelEngine {
    private static let descriptor = BackendDescriptor(id: "mlx.audio.mrt3", version: "1", capabilities: [.audioGeneration])
    private static let changed = InferenceFailure.inputIntegrityChanged("Accompaniment installation changed")
    private let context: EngineLaunch

    init(_ context: EngineLaunch) { self.context = context }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration spec: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(context.artifacts, model: model.directory)
        guard context.models.contains(spec), residency == .full, spec.residency == [.full],
              spec.engine.id == Self.engineID, spec.executionRevision == model.revision,
              spec.memory == ["baseBytes": 3_393_967_236, "workspaceBytes": 4_294_967_296],
              spec.engine.config == ["sampleRate": .int(48000), "maxSourceSeconds": .int(120)] else { throw Self.changed }
        let seal = try ModelExecutionSeal.capture(model, backend: Self.descriptor, names: spec.files.map(\.path))
        return EngineInspection(seal: seal.token, retainedBytes: 3_393_967_236, requiredFreeBytes: 0, needsCopy: false)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No preparation step")
    }

    public func estimate(_ job: EngineJob, declaration spec: EngineDeclaration) throws -> [EngineEstimate] {
        let call = job.invocation
        guard call.task == .music, call.modelID == spec.id, let seed = call.seed, UInt32(exactly: seed) != nil,
              call.inputs["prompt"]?.count == 1, case .text(let text) = call.inputs["prompt"]?.first,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 4096,
              call.inputs["sourceAudio"]?.count == 1, case .audioSource(let source)? = call.inputs["sourceAudio"]?.first,
              (8000...192000).contains(source.sampleRate), (1...2).contains(source.channels),
              source.frameCount > 0, source.frameCount <= Int64(source.sampleRate) * 120,
              case .text(let role)? = call.parameters["role"], ["bass", "drums", "other"].contains(role),
              try inspect(job.model, residency: call.residency, declaration: spec).seal == job.seal else {
            throw Self.changed
        }
        return [.init(method: nil, version: 1, resources: .init(peakBytes: 3_393_967_236 + 4_294_967_296))]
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
        _ = try AudioFileSystem.regularFile(audio.url, label: "Accompaniment WAV", maximumBytes: 64 << 20)
        try Task.checkCancellation()
        try await emit(.artifact(audio))
        return result
    }

    public func release() async {}
}
#endif
