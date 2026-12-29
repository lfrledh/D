import DCore
import DInference
import DMLXBackend
import Foundation

/// A standalone score document binds two independently granted roots.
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
        let total = try Self.checkPins(inventory, declaration: declaration)
        return .init(seal: try seal(), retainedBytes: total, requiredFreeBytes: 0, needsCopy: false)
    }

    static func checkPins(_ inventory: SingingModelInventory, declaration: EngineDeclaration) throws -> UInt64 {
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
        return total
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
    public static var package: EnginePackageLayout? {
        .init(directory: "SingingEngine.dengine", kind: "d-singing-engine", script: "provider/d_singing_app.py",
            model: "model-manifests/qixuan-bigvgan-profile-v1.json", vendor: "SingingVendor",
            dependencies: ["provider/d_singing_render.py", "provider/d_singing_prepare.py", "provider/d_singing_timing.py",
                           "provider/d_singing_qixuan.py", "provider/d_audio_contract.py",
                           "model-manifests/qixuan-bigvgan-mps-fp32-profile-v1.json", "SingingVendor/source-manifest.json"])
    }

    public static func install(_ context: EngineLaunch) throws -> [EngineInstallation] {
        guard let resources = context.resources else { return [] }
        let adapter = InstalledScoreEngine(resources, root: context.artifacts)
        let host = try context.declaredProcess(adapter, id: engineID)
        return [.init(host, capability: .task) { reference, spec in
            guard spec.offered, host.declarations.contains(spec) else { throw InferenceFailure.unknownBackend(engineID) }
            _ = try await adapter.inspect(reference, residency: .full, declaration: spec)
            return reference
        }]
    }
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
        guard let profile = SingingBackendConfiguration.profile(for: score.score.profileID) else {
            throw InferenceFailure.invalidRequest("Unknown score device")
        }
        let wire = try SingingRequestWire.encode(score)
        let call = try declaration.invocation(for: .music,
            inputs: ["notes": [.text(String(decoding: wire, as: UTF8.self))]],
            parameters: ["device": .text(profile.vocoderDevice.rawValue.uppercased())],
            outputDirectory: options.output)
        let config = SingingBackendConfiguration(pythonExecutable: options.executable, providerScript: options.provider,
            vendorDirectory: options.vendor, profileManifest: options.manifest, artifactDirectory: options.output, timeoutSeconds: options.timeout)
        let engine = try SingingEngine(service: SingingBackend(configuration: config), configuration: config,
                                       score: score, invocation: call)
        let host = try NativeEngineHost(implementation: engine, id: engineID, directory: options.output, mode: .subprocess) { request, _ in
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        return try (host.scoped(to: options.model.directory, declaration: declaration),
                    .freeze(id: score.id, model: options.model, input: .declared(call), memoryBudgetBytes: options.budget))
    }
}
