import DCore
import DInference
import DRuntime
import Foundation

/// A resident audio process takes its code identity and limits from a compiled
/// factory. Neither an installed directory nor a saved graph can supply them.
public actor SignedAudioProcess: ModelEngine {
    public enum Input: Sendable {
        case text
        case conditioned(maximumBytes: Int, seconds: Int64, allowed: [String: [String]])
    }

    private static let changed = InferenceFailure.inputIntegrityChanged("Audio installation changed")
    private let context: EngineLaunch
    private let layout: EnginePackageLayout
    private let descriptor: BackendDescriptor
    private let input: Input
    private let configuration: [String: TextJSONValue]
    private let workspace: UInt64

    private init(_ context: EngineLaunch, descriptor: BackendDescriptor, layout: EnginePackageLayout,
                 input: Input, configuration: [String: TextJSONValue], workspace: UInt64) {
        self.context = context
        self.layout = layout
        self.descriptor = descriptor
        self.input = input
        self.configuration = configuration
        self.workspace = workspace
    }

    public static func install(_ context: EngineLaunch, descriptor: BackendDescriptor, layout: EnginePackageLayout,
                               input: Input, configuration: [String: TextJSONValue],
                               workspace: UInt64) throws -> [EngineInstallation] {
        let engine = SignedAudioProcess(context, descriptor: descriptor, layout: layout, input: input,
                          configuration: configuration, workspace: workspace)
        let host = try NativeEngineHost(implementation: engine, id: descriptor.id, directory: context.artifacts,
            mode: .subprocess, defaultBudget: context.budget) { request, _ in
                throw InferenceFailure.unsupportedCapability(request.input.capability)
            }
        return [.init(host) { model, spec in
            _ = try await engine.inspect(model, residency: .full, declaration: spec)
            return model
        }]
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration spec: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try ImageArtifactTransaction.validateRoot(context.artifacts, model: model.directory)
        guard context.models.contains(spec), residency == .full, spec.residency == [.full],
              spec.engine.id == descriptor.id, spec.executionRevision == model.revision,
              spec.preparation.isEmpty, spec.engine.config == configuration else { throw Self.changed }
        var bytes: UInt64 = 0
        for file in spec.files {
            let next = bytes.addingReportingOverflow(file.size)
            guard !next.overflow else { throw Self.changed }
            bytes = next.partialValue
        }
        guard bytes > 0, bytes <= UInt64.max - workspace,
              spec.memory == ["baseBytes": bytes, "workspaceBytes": workspace] else { throw Self.changed }
        let seal = try ModelExecutionSeal.capture(model, backend: descriptor, names: spec.files.map(\.path))
        return EngineInspection(seal: seal.token, retainedBytes: bytes, requiredFreeBytes: 0, needsCopy: false)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No preparation step")
    }

    public func estimate(_ job: EngineJob, declaration spec: EngineDeclaration) throws -> [EngineEstimate] {
        let call = job.invocation
        guard call.modelID == spec.id, let seed = call.seed else { throw Self.changed }
        switch input {
        case .text:
            guard call.task == .speech, call.inputs.count == 1,
                  call.inputs["text"]?.count == 1, case .text(let text) = call.inputs["text"]?.first,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Self.changed }
        case .conditioned(let maximumBytes, let seconds, let allowed):
            guard call.task == .music, UInt32(exactly: seed) != nil, call.inputs.count == 2,
                  call.inputs["prompt"]?.count == 1, case .text(let text) = call.inputs["prompt"]?.first,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= maximumBytes,
                  call.inputs["sourceAudio"]?.count == 1, case .audioSource(let source)? = call.inputs["sourceAudio"]?.first,
                  (8000...192000).contains(source.sampleRate), (1...2).contains(source.channels),
                  seconds > 0, seconds <= Int64.max / 192000,
                  source.frameCount > 0, source.frameCount <= Int64(source.sampleRate) * seconds else { throw Self.changed }
            for (key, options) in allowed {
                guard case .text(let value)? = call.parameters[key], options.contains(value) else { throw Self.changed }
            }
        }
        let inspection = try inspect(job.model, residency: call.residency, declaration: spec)
        guard inspection.seal == job.seal else { throw Self.changed }
        return [.init(method: nil, version: 1, resources: .init(peakBytes: inspection.retainedBytes + workspace))]
    }

    public func run(_ job: EngineJob, declaration spec: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        guard spec.offered, let resources = context.resources, resources.package == layout,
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
              result.artifacts.count == 1, let audio = result.artifacts.first else { throw Self.changed }
        _ = try AudioFileSystem.regularFile(audio.url, label: "Generated WAV", maximumBytes: 64 << 20)
        try Task.checkCancellation()
        try await emit(.artifact(audio))
        return result
    }

    public func release() async {}
}
