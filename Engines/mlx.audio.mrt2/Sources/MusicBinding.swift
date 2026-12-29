import DMLXBackend
import DInference
import Foundation

public typealias MLXMRT2Backend = NativeEngineHost<MusicEngine>

public extension NativeEngineHost where Implementation == MusicEngine {
    var executionCapability: AudioExecutionCapability { implementation.executionCapability }

    init(configuration: MRT2BackendConfiguration) throws {
        let engine = try MusicEngine(configuration: configuration)
        try self.init(implementation: engine, id: MusicEngine.descriptor.id, directory: configuration.artifactDirectory,
                      mode: .subprocess) { request, models in
            guard case .audio(let audio) = request.input,
                  let spec = models.first(where: { $0.executionRevision == request.model.revision }) else {
                throw InferenceFailure.invalidRequest("Missing fixed music configuration")
            }
            return try spec.noteInvocation(audio, directory: configuration.artifactDirectory)
        }
    }
}

extension MusicEngine {
    static func audio(_ invocation: EngineInvocation) throws -> AudioRequest {
        try invocation.noteArguments()
    }

    static func seal(_ model: ModelReference) throws -> String {
        try ModelExecutionSeal.capture(model, backend: descriptor, names: MRT2ModelInventory.requiredFiles.map(\.path)).token
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try configuration.confirmDeployment?()
        let files = MRT2ModelInventory.requiredFiles
        guard declaration.repository == MRT2ModelInventory.repository, declaration.revision == MRT2ModelInventory.revision,
              model.revision == declaration.revision, declaration.engine.id == Self.descriptor.id, residency == .full,
              declaration.engine.config == ["frameRate": .int(25), "channels": .int(2), "sampleRate": .int(48000)],
              declaration.memory == ["baseBytes": 3221225472, "bytesPerFrame": 46080],
              files.count == declaration.files.count, files.allSatisfy({ file in
                  declaration.files.contains { $0.path == file.path && $0.size == file.size && $0.sha256 == file.sha256
                      && $0.digestAlgorithm != .gitBlobSHA1 }
              }) else { throw InferenceFailure.inputIntegrityChanged("Music manifest changed") }
        return try .init(seal: Self.seal(model), retainedBytes: files.reduce(0) { $0 + $1.size },
                         requiredFreeBytes: 0, needsCopy: false)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        let audio = try Self.audio(job.invocation)
        let inventory = try MRT2ModelInventory.inspect(.init(model: job.model, input: .audio(audio)),
                                                       configuration: configuration)
        return [.init(method: nil, version: 1, resources: .init(peakBytes: inventory.estimatedPeakBytes))]
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No music conversion step")
    }
}
