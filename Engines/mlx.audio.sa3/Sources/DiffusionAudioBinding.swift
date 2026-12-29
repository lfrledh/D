import DMLXBackend
import DInference
import DRuntime
import Foundation

public typealias MLXAudioBackend = NativeEngineHost<DiffusionAudioEngine>

public extension NativeEngineHost where Implementation == DiffusionAudioEngine {
    var executionCapability: AudioExecutionCapability { implementation.executionCapability }

    init(configuration: AudioBackendConfiguration) throws {
        let engine = try DiffusionAudioEngine(configuration: configuration)
        try self.init(implementation: engine, id: DiffusionAudioEngine.descriptor.id,
                      directory: configuration.artifactDirectory, mode: .subprocess) { request, models in
            guard case .audio(let audio) = request.input,
                  let spec = models.first(where: { $0.executionRevision == request.model.revision &&
                      $0.engine.config["profile"] == .string(configuration.profile.rawValue) }) else {
                throw InferenceFailure.invalidRequest("Missing audio configuration")
            }
            return try DiffusionAudioEngine.invocation(audio, spec, configuration.artifactDirectory)
        }
    }
}

extension DiffusionAudioEngine {
    static func invocation(_ audio: AudioRequest, _ spec: EngineDeclaration, _ directory: URL) throws -> EngineInvocation {
        try audio.validate()
        guard let settings = audio.diffusion else { throw InferenceFailure.invalidRequest("Absent music parameters") }
        func scalar<T: BinaryFloatingPoint>(_ value: T) throws -> EngineScalar {
            guard value.isFinite,
                  let decimal = Decimal(string: String(describing: value), locale: Locale(identifier: "en_US_POSIX")) else {
                throw InferenceFailure.invalidRequest("Unrepresentable parameter")
            }
            return .number(decimal)
        }
        var ports: [String: [EngineInputValue]] = ["prompt": [.text(audio.prompt)]]
        if let source = audio.source { ports["sourceAudio"] = [.audioSource(source)] }
        var fields: [String: EngineScalar] = [
            // Old records distinguish an omitted strategy from explicit residency.
            // Both run resident until a separately approved lower-memory route is selected.
            "recordedLoading": .flag(settings.loadingStrategy == .resident),
            "mode": .text(audio.operation.rawValue), "duration": try scalar(audio.durationSeconds),
            "steps": .number(Decimal(settings.steps)), "guidance": try scalar(settings.guidanceScale),
            "strength": try scalar(settings.strength), "seed": .number(Decimal(audio.seed))
        ]
        if let region = audio.editRegion {
            fields["startFrame"] = .number(Decimal(region.startFrame))
            fields["endFrame"] = .number(Decimal(region.endFrame))
        }
        let call = try spec.invocation(for: .music, inputs: ports, parameters: fields,
                                       method: settings.loadingStrategy == .ssdLayered ? .layered : nil,
                                       outputDirectory: directory)
        guard try Self.audio(call) == audio else { throw InferenceFailure.invalidRequest("Audio parameter round-trip") }
        return call
    }

    static func audio(_ call: EngineInvocation) throws -> AudioRequest {
        func number<T: LosslessStringConvertible>(_ id: String) throws -> T {
            guard case .number(let n) = call.parameters[id], let value = T(n.description) else {
                throw InferenceFailure.invalidRequest("Invalid audio value: " + id)
            }
            return value
        }
        guard call.task == .music, call.method == nil || call.method == .layered,
              case .text(let prompt)? = call.inputs["prompt"]?.first, let seed = call.seed,
              case .text(let mode)? = call.parameters["mode"], let operation = AudioOperation(rawValue: mode)
        else { throw InferenceFailure.invalidRequest("Invalid audio request") }
        var source: AudioSourceReference?
        if let port = call.inputs["sourceAudio"] {
            guard case .audioSource(let ref)? = port.first else { throw InferenceFailure.invalidRequest("sourceAudio") }
            source = ref
        }
        var region: AudioEditRegion?
        if call.parameters["startFrame"] != nil || call.parameters["endFrame"] != nil {
            region = .init(startFrame: try number("startFrame"), endFrame: try number("endFrame"))
        }
        let audio = AudioRequest(operation: operation, prompt: prompt, durationSeconds: try number("duration"),
            seed: seed, steps: try number("steps"), guidanceScale: try number("guidance"),
            strength: try number("strength"), source: source, editRegion: region,
            loadingStrategy: call.method == .layered ? .ssdLayered :
                (call.parameters["recordedLoading"] == .flag(true) ? .resident : nil))
        try audio.validate()
        return audio
    }

    static func checkFiles(_ inventory: AudioModelInventory, _ spec: EngineDeclaration) throws {
        guard spec.files.count == inventory.weights.count,
              inventory.weights.allSatisfy({ weight in spec.files.contains {
                  $0.path == weight.path && $0.size == weight.size && $0.sha256 == weight.sha256 && $0.digestAlgorithm != .gitBlobSHA1
              } }) else { throw InferenceFailure.inputIntegrityChanged("Audio manifest differs from declaration") }
    }

    static func seal(_ ref: ModelReference, _ inventory: AudioModelInventory) throws -> String {
        try ModelExecutionSeal.capture(ref, backend: descriptor, names: inventory.weights.map(\.path)).token
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        let configuration = try configuration(for: declaration)
        var memory: [String: UInt64] = ["baseBytes": 1073741824, "perSecondBytes": 67108864]
        if configuration.profile == .smMusic {
            memory["layeredTextBytes"] = 407379584
            memory["layeredDiTBytes"] = 71502368
        }
        guard declaration.residency == (configuration.profile == .smMusic ? [.full, .low] : [.full]),
              declaration.residency.contains(residency), declaration.engine.id == Self.descriptor.id,
              declaration.repository == AudioModelInventory.repository,
              declaration.revision == AudioModelInventory.revision,
              model.revision == declaration.executionRevision,
              declaration.engine.config == ["channels": .int(2), "sampleRate": .int(44100),
                                             "profile": .string(configuration.profile.rawValue)],
              declaration.memory == memory
        else { throw InferenceFailure.inputIntegrityChanged("Unexpected audio configuration") }
        try configuration.confirmDeployment?()
        let sample = AudioRequest(operation: .generate, prompt: "inventory check", durationSeconds: 1,
                                  seed: 0, steps: 8)
        let inventory = try AudioModelInventory.inspect(.init(model: model, input: .audio(sample)), configuration: configuration)
        try Self.checkFiles(inventory, declaration)
        return try .init(seal: Self.seal(model, inventory), retainedBytes: inventory.weights.reduce(0) { $0 + $1.size },
                         requiredFreeBytes: 0, needsCopy: false)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        let configuration = try configuration(for: declaration)
        guard job.invocation.modelID == declaration.id else {
            throw InferenceFailure.inputIntegrityChanged("Audio model changed")
        }
        let audio = try Self.audio(job.invocation)
        guard let diffusion = audio.diffusion else { throw InferenceFailure.invalidRequest("Missing settings") }
        return try declaration.residency.map { mode in
            let method: LowMemoryMethod? = mode == .low ? .layered : nil
            let input = AudioRequest(operation: audio.operation, prompt: audio.prompt,
                durationSeconds: audio.durationSeconds, seed: audio.seed, steps: diffusion.steps,
                guidanceScale: diffusion.guidanceScale, strength: diffusion.strength, source: audio.source,
                editRegion: audio.editRegion, loadingStrategy: method == nil ? .resident : .ssdLayered)
            let inventory = try AudioModelInventory.inspect(.init(model: job.model, input: .audio(input)),
                                                           configuration: configuration)
            try Self.checkFiles(inventory, declaration)
            guard try Self.seal(job.model, inventory) == job.seal else {
                throw InferenceFailure.inputIntegrityChanged("Changed audio weights")
            }
            return .init(method: method, version: 1, resources: .init(peakBytes: inventory.estimatedPeakBytes, confidence: .estimated))
        }
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) async throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("No preparation step")
    }
}
