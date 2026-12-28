import DMLXBackend
import Darwin
import DInference
import DRuntime
import Foundation

public typealias ExternalACEBackend = NativeEngineHost<ACEEngine>

public extension NativeEngineHost where Implementation == ACEEngine {
    var executionCapability: AudioExecutionCapability { implementation.executionCapability }

    func validateModel(at model: URL) async throws -> ModelReference {
        try await implementation.validateModel(at: model)
    }

    init(configuration: ACEBackendConfiguration) throws {
        let engine = try ACEEngine(configuration: configuration)
        try self.init(implementation: engine, id: ACEEngine.descriptor.id,
                      directory: configuration.artifactDirectory, mode: .subprocess) { request, models in
            guard case .audio(let audio) = request.input,
                  let spec = models.first(where: { $0.executionRevision == request.model.revision }) else {
                throw InferenceFailure.invalidRequest("Missing music configuration")
            }
            return try ACEEngine.invocation(audio, spec, configuration.artifactDirectory)
        }
    }
}

extension ACEEngine {
    static func invocation(_ audio: AudioRequest, _ spec: EngineDeclaration, _ directory: URL) throws -> EngineInvocation {
        try audio.validate()
        guard let settings = audio.ace else { throw InferenceFailure.invalidRequest("Absent music parameters") }
        func scalar<T: BinaryFloatingPoint>(_ value: T) throws -> EngineScalar {
            guard value.isFinite, let decimal = Decimal(string: String(describing: value), locale: Locale(identifier: "en_US_POSIX"))
            else { throw InferenceFailure.invalidRequest("Unrepresentable parameter") }
            return .number(decimal)
        }
        var ports: [String: [EngineInputValue]] = ["prompt": [.text(audio.prompt)]]
        var fields: [String: EngineScalar] = [
            "mode": .text(audio.operation.rawValue), "duration": try scalar(audio.durationSeconds),
            "steps": .number(Decimal(settings.steps)), "guidance": try scalar(settings.guidanceScale),
            "seed": .number(Decimal(audio.seed))
        ]
        if let source = audio.source { ports["sourceAudio"] = [.audioSource(source)] }
        if let reference = settings.referenceAudio { ports["referenceAudio"] = [.audioSource(reference)] }
        if let bpm = settings.bpm { fields["bpm"] = .number(Decimal(bpm)) }
        if let key = settings.keyScale { fields["keyScale"] = .text(key) }
        if let meter = settings.timeSignature { fields["meter"] = .text(meter.rawValue) }
        switch settings.vocal {
        case .instrumental: fields["vocal"] = .text("instrumental")
        case let .lyrics(text, language):
            fields["vocal"] = .text("lyrics")
            ports["lyrics"] = [.text(text)]
            fields["language"] = .text(language)
        }
        switch settings.editOptions {
        case .cover(let cover, let noise):
            fields["coverStrength"] = try scalar(cover)
            fields["noiseStrength"] = try scalar(noise)
        case .repaint(let strength):
            fields["repaintStrength"] = try scalar(strength)
        case nil: break
        }
        if let region = audio.editRegion {
            fields["startFrame"] = .number(Decimal(region.startFrame))
            fields["endFrame"] = .number(Decimal(region.endFrame))
        }
        let call = try spec.invocation(for: .music, inputs: ports, parameters: fields,
                                       method: settings.loadingStrategy == .ssdLayered ? .layered : nil,
                                       outputDirectory: directory)
        guard try Self.audio(call) == audio else { throw InferenceFailure.invalidRequest("Music parameter round-trip") }
        return call
    }

    static func audio(_ call: EngineInvocation) throws -> AudioRequest {
        func number<T: LosslessStringConvertible>(_ id: String) throws -> T {
            guard case .number(let n) = call.parameters[id], let v = T(n.description) else {
                throw InferenceFailure.invalidRequest("Invalid music value: " + id)
            }
            return v
        }
        func text(_ id: String) throws -> String {
            guard case .text(let value) = call.parameters[id] else { throw InferenceFailure.invalidRequest(id) }
            return value
        }
        func file(_ id: String) throws -> AudioSourceReference? {
            guard let port = call.inputs[id] else { return nil }
            guard case .audioSource(let source)? = port.first else { throw InferenceFailure.invalidRequest(id) }
            return source
        }
        guard call.task == .music, call.method == nil || call.method == .layered,
              case .text(let prompt)? = call.inputs["prompt"]?.first, let seed = call.seed,
              let operation = AudioOperation(rawValue: try text("mode")) else {
            throw InferenceFailure.invalidRequest("Invalid music request")
        }
        let vocal: ACEVocalCondition
        switch try text("vocal") {
        case "instrumental": vocal = .instrumental
        case "lyrics":
            guard case .text(let words)? = call.inputs["lyrics"]?.first else { throw InferenceFailure.invalidRequest("lyrics") }
            vocal = .lyrics(text: words, language: try text("language"))
        default: throw InferenceFailure.invalidRequest("vocal")
        }
        let edit: ACEEditOptions?
        var region: AudioEditRegion?
        switch operation {
        case .generate: edit = nil
        case .variation: edit = .cover(audioCoverStrength: try number("coverStrength"), noiseStrength: try number("noiseStrength"))
        case .inpaint:
            edit = .repaint(strength: try number("repaintStrength"))
            region = .init(startFrame: try number("startFrame"), endFrame: try number("endFrame"))
        }
        let meter = try call.parameters["meter"].map { _ in
            guard let value = ACETimeSignature(rawValue: try text("meter")) else { throw InferenceFailure.invalidRequest("meter") }
            return value
        }
        let settings = ACERequest(vocal: vocal, bpm: try call.parameters["bpm"].map { _ in try number("bpm") },
                                  keyScale: try call.parameters["keyScale"].map { _ in try text("keyScale") },
                                  timeSignature: meter, steps: try number("steps"), guidanceScale: try number("guidance"),
                                  referenceAudio: try file("referenceAudio"), editOptions: edit,
                                  loadingStrategy: call.method == nil ? .resident : .ssdLayered)
        let result = AudioRequest(operation: operation, prompt: prompt, durationSeconds: try number("duration"),
                                  seed: seed, ace: settings, source: try file("sourceAudio"), editRegion: region)
        try result.validate()
        return result
    }
}

extension ACEEngine {
    private static let preparedFolder = "D-ACE-F32-v1"
    private static let preparedPaths = ["manifest.json", "resident.safetensors"] +
        (0..<32).map { String(format: "layer-%03d.safetensors", $0) }

    private static func seal(_ model: ModelReference, names: [String]) throws -> (String, String?, UInt64) {
        let folder = model.directory.appendingPathComponent(preparedFolder)
        var components: [String] = []
        var bytes: UInt64 = 0
        var info = stat()
        if lstat(folder.path, &info) == 0 {
            try AudioFileSystem.validateDirectory(folder, label: "Prepared music model")
            for file in preparedPaths {
                let identity = try AudioFileSystem.regularFile(folder.appendingPathComponent(file),
                    label: "Prepared music file", maximumBytes: nil)
                guard identity.size > 0, bytes <= UInt64.max - UInt64(identity.size) else {
                    throw InferenceFailure.invalidResourceEstimate
                }
                bytes += UInt64(identity.size)
                components.append(preparedFolder + "/" + file)
            }
        } else if errno != ENOENT { throw InferenceFailure.inputIntegrityChanged("Inaccessible preparation") }
        let source = try ModelExecutionSeal.capture(model, backend: descriptor, names: names)
        let derived = components.isEmpty ? nil :
            try ModelExecutionSeal.capture(model, backend: descriptor, names: components).token
        return (source.token, derived, bytes)
    }

    static func verifyBinding(_ task: EngineJob, inventory: ACEModelInventory) throws {
        let actual = try seal(task.model, names: inventory.files.map(\.file.path))
        guard actual.0 == task.seal, actual.1 == task.componentSeal else {
            throw InferenceFailure.inputIntegrityChanged("Music files changed after admission")
        }
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) throws -> EngineInspection {
        try Task.checkCancellation()
        try configuration.confirmDeployment?()
        guard declaration.engine.id == Self.descriptor.id,
              declaration.engine.config == ["channels": .int(2), "sampleRate": .int(48000), "layerCount": .int(32)],
              declaration.memory == ["residentReserveBytes": 8589934592, "layeredReserveBytes": 2147483648],
              model.revision == ACEModelInventory.modelRevision, declaration.revision == model.revision,
              declaration.repository == ACEModelInventory.modelRepository else {
            throw InferenceFailure.inputIntegrityChanged("Music configuration changed")
        }
        // Use the signed deployment inventory for a bounded identity probe. estimate and run
        // independently verify the complete files and the provider, including older inventories.
        let (data, _) = try AudioFileSystem.readRegularFile(configuration.modelManifest,
            label: "Model inventory", maximumBytes: 2 * 1024 * 1024)
        let manifest = try JSONDecoder().decode(ACEModelInventory.Manifest.self, from: data)
        let files = manifest.files.filter { !$0.path.hasSuffix(".py") }
        guard manifest.modelRevision == declaration.revision, manifest.modelRepository == declaration.repository,
              files.allSatisfy({ $0.path.hasPrefix("checkpoints/") }) else {
            throw InferenceFailure.inputIntegrityChanged("Unexpected checkpoint source")
        }
        let (seal, componentSeal, preparedBytes) = try Self.seal(model, names: files.map(\.path))
        var retained = preparedBytes
        let copy = residency == .low && preparedBytes == 0
        for file in files {
            let url = model.directory.appendingPathComponent(file.path)
            let identity = try AudioFileSystem.regularFile(url, label: "Checkpoint", maximumBytes: nil)
            guard identity.size > 0, UInt64(identity.size) == file.size, retained <= UInt64.max - file.size else {
                throw InferenceFailure.invalidResourceEstimate
            }
            retained += file.size
            if copy && file.role == "xl" && file.path.hasSuffix(".safetensors") {
                for (key, count) in try ACEResourceEstimate.tensorElementCounts(at: url, expected: identity)
                    where key.hasPrefix("decoder.") {
                    guard count <= (UInt64.max - retained) / 4 else { throw InferenceFailure.invalidResourceEstimate }
                    retained += 4 * count
                }
            }
        }
        // Staging, managed originals, 34 derived headers and journal headroom.
        let allowance: UInt64 = copy ? 34 * 1024 * 1024 : 0
        guard retained <= UInt64.max - allowance else { throw InferenceFailure.invalidResourceEstimate }
        return .init(seal: seal, retainedBytes: retained + allowance,
                     requiredFreeBytes: copy ? retained + allowance : 0, needsCopy: copy, componentSeal: componentSeal)
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) throws -> [EngineEstimate] {
        let audio = try Self.audio(job.invocation)
        guard let settings = audio.ace else { throw InferenceFailure.invalidRequest("Missing audio settings") }
        try executionCapability.validateDuration(audio.durationSeconds)
        let inventory = try ACEModelInventory.inspect(.init(model: job.model, input: .audio(audio)),
                                                       configuration: configuration)
        try Self.verifyBinding(job, inventory: inventory)
        let low = try ACEResourceEstimate.layered(root: inventory.root, files: inventory.files,
                                                  duration: audio.durationSeconds, guidance: settings.guidanceScale)
        return [.init(method: nil, version: 1, resources: .init(peakBytes: inventory.fullPeakBytes, confidence: .estimated)),
                .init(method: .layered, version: 1, resources: .init(peakBytes: low, confidence: .estimated))]
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) async throws -> EngineInspection {
        guard request.resume == nil, request.step.engine == Self.descriptor.id,
              request.step.version == 1, request.step.converter == "decoder-layers-f32",
              request.step.residency == .low, declaration.preparation.contains(request.step),
              try inspect(request.source, residency: .low, declaration: declaration).seal == request.seal else {
            throw InferenceFailure.inputIntegrityChanged("Changed music preparation request")
        }
        try await converter.prepare(source: request.source.directory, destination: request.staging,
                                    declaration: declaration)
        try Task.checkCancellation()
        guard try inspect(request.source, residency: .low, declaration: declaration).seal == request.seal else {
            throw InferenceFailure.inputIntegrityChanged("Changed preparation source")
        }
        // The converter returns an unpublished component, never a selectable installation.
        let staged = ModelReference(directory: request.staging, revision: request.source.revision)
        let stagedSeal = try ModelExecutionSeal.capture(staged, backend: Self.descriptor, names: Self.preparedPaths)
        var size: UInt64 = 0
        for name in Self.preparedPaths {
            let file = try AudioFileSystem.regularFile(request.staging.appendingPathComponent(name),
                                                       label: "Converted component", maximumBytes: nil)
            guard file.size > 0, size <= UInt64.max - UInt64(file.size) else { throw InferenceFailure.invalidResourceEstimate }
            size += UInt64(file.size)
        }
        return .init(seal: stagedSeal.token, retainedBytes: size, requiredFreeBytes: 0, needsCopy: true)
    }
}
