import DCore
import DInference
import DMLXBackend
import Foundation

/// No app installation. This recipe requires two independently granted roots.
public struct SingingEngine: ModelEngine {
    let service: SingingBackend
    let configuration: SingingBackendConfiguration
    let score: SingingJob
    let invocation: EngineInvocation

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) async throws -> EngineInspection {
        guard model == score.model, residency == .full, declaration.id == invocation.modelID,
              declaration.engine.config["vocoderRevision"] == .string(SingingBackendConfiguration.vocoderRevision),
              declaration.engine.config["sampleRate"] == .int(44100),
              case .array(let profiles) = declaration.engine.config["profiles"],
              profiles.contains(.string(score.score.profileID)),
              declaration.engine.config["channels"] == .int(1) else {
            throw InferenceFailure.inputIntegrityChanged("Changed vocal recipe")
        }
        let inventory = try SingingModelInventory.inspect(score, configuration: configuration)
        let expected = [("bank", inventory.profile.bankFiles), ("vocoder", inventory.profile.vocoderFiles)]
        var total: UInt64 = 0
        var checked = 0
        for (root, files) in expected {
            for file in files {
                guard declaration.files.contains(where: {
                    $0.path == root + "/" + file.path && $0.size == file.byteCount &&
                    $0.sha256 == file.sha256 && $0.digestAlgorithm != .gitBlobSHA1
                }) else { throw InferenceFailure.inputIntegrityChanged("Changed score resources") }
                total += file.byteCount
                checked += 1
            }
        }
        guard checked == declaration.files.count, declaration.memory["modelBytes"] == total else {
            throw InferenceFailure.inputIntegrityChanged("Changed material count")
        }
        return .init(seal: try seal(), retainedBytes: total, requiredFreeBytes: 0, needsCopy: false)
    }

    private func seal() throws -> String {
        try DChecksum.sha256(SingingRequestWire.encode(score))
    }

    private func check(_ job: EngineJob, _ declaration: EngineDeclaration) throws {
        guard job.id == score.id, job.model == score.model, job.invocation == invocation,
              job.invocation.modelID == declaration.id, job.seal == (try seal()) else {
            throw InferenceFailure.inputIntegrityChanged("Changed score")
        }
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) async throws -> [EngineEstimate] {
        try check(job, declaration)
        return [.init(method: nil, version: 1, resources: try await service.estimate(score))]
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) async throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("This profile uses the two original folders")
    }

    public func run(_ job: EngineJob, declaration: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try check(job, declaration)
        return try await service.execute(score, emit: emit)
    }

    public func release() async { await service.release() }
}

extension SingingEngine: EngineFactory {
    public static var engineID: String { "audio.singing.qixuan" }
    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] { [] }
}

extension SingingEngine: DocumentCommandProvider {
    package static func openCommand(_ options: DocumentCommand, declaration: EngineDeclaration) throws
        -> (any InferenceBackend, InferenceRequest) {
        let component = ModelReference(directory: options.component, revision: SingingBackendConfiguration.vocoderRevision)
        let score = try options.legacy
            ? SingingJob.readLegacy(options.document, bank: options.model, vocoder: component)
            : SingingRequestWire.decode(options.document, model: options.model, vocoder: component,
                                        memoryBudgetBytes: options.budget)
        guard score.memoryBudgetBytes == nil || score.memoryBudgetBytes == options.budget else {
            throw InferenceFailure.invalidRequest("Budget differs from recorded request")
        }
        let wire = try SingingRequestWire.encode(score)
        let call = try declaration.invocation(for: .music,
            inputs: ["notes": [.text(String(decoding: wire, as: UTF8.self))]], parameters: [:],
            outputDirectory: options.output)
        let config = SingingBackendConfiguration(pythonExecutable: options.executable, providerScript: options.provider,
            vendorDirectory: options.vendor, profileManifest: options.manifest, artifactDirectory: options.output, timeoutSeconds: options.timeout)
        let engine = try SingingEngine(service: SingingBackend(configuration: config), configuration: config,
                                       score: score, invocation: call)
        let host = try NativeEngineHost(implementation: engine, id: engineID, directory: options.output) { request, _ in
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        return try (host.scoped(to: options.model.directory, declaration: declaration),
                    .freeze(id: score.id, model: options.model, input: .declared(call), memoryBudgetBytes: options.budget))
    }
}
