import DCore
import DInference
import DMLXBackend
import DRuntime
import Foundation

/// A library installation owns both pinned components. Unlike the document CLI,
/// it cannot grant additional model paths through user-supplied score data.
actor InstalledScoreEngine: ModelEngine {
    private let resources: EngineResources
    private let root: URL
    private var current: SingingBackend?
    private var rendering = false
    private var releasing = false
    private var releasePending = false

    init(_ resources: EngineResources, root: URL) {
        self.resources = resources
        self.root = root
    }

    private func project(_ reference: ModelReference, _ declaration: EngineDeclaration,
                         grid: MelodyGrid, device: String, id: UUID, budget: UInt64?) throws
        -> (SingingBackendConfiguration, SingingJob) {
        try resources.confirmUnchanged()
        guard reference.revision == declaration.executionRevision,
              declaration.revision == SingingBackendConfiguration.bankArchiveSHA256,
              declaration.engine.id == SingingEngine.engineID,
              declaration.engine.config["vocoderRevision"] == .string(SingingBackendConfiguration.vocoderRevision),
              declaration.engine.config["sampleRate"] == .int(44_100),
              declaration.engine.config["channels"] == .int(1),
              case .array(let profiles)? = declaration.engine.config["profiles"] else {
            throw InferenceFailure.inputIntegrityChanged("Changed score installation")
        }
        let profile: String, manifest: URL
        switch device {
        case "CPU":
            profile = SingingBackendConfiguration.profileID
            manifest = resources.modelManifest
        case "MPS":
            profile = SingingBackendConfiguration.mpsProfileID
            manifest = resources.modelManifest.deletingLastPathComponent()
                .appendingPathComponent("qixuan-bigvgan-mps-fp32-profile-v1.json")
        default: throw InferenceFailure.invalidRequest("Unknown score device")
        }
        guard profiles.contains(.string(profile)) else { throw InferenceFailure.invalidRequest("Unavailable score device") }
        let config = SingingBackendConfiguration(pythonExecutable: resources.pythonExecutable,
            providerScript: resources.providerScript, vendorDirectory: resources.vendorDirectory,
            profileManifest: manifest, artifactDirectory: root)
        let bank = ModelReference(directory: reference.directory.appendingPathComponent("bank", isDirectory: true),
                                  revision: declaration.revision)
        let vocoder = ModelReference(directory: reference.directory.appendingPathComponent("vocoder", isDirectory: true),
                                     revision: SingingBackendConfiguration.vocoderRevision)
        let lexicon = try MandarinLexicon(bank: bank, configuration: config, profileID: profile)
        do {
            return (config, try lexicon.freeze(grid, id: id, bank: bank, vocoder: vocoder, budget: budget))
        } catch ScoreIssue.reading(let index) {
            throw InferenceFailure.invalidRequest("Unknown pronunciation at row \(index + 1)", presentationCode: "melody.reading")
        }
    }

    func inspect(_ model: ModelReference, residency: EngineResidency,
                 declaration: EngineDeclaration) async throws -> EngineInspection {
        guard residency == .full, let example = declaration.initialMelody else {
            throw InferenceFailure.invalidRequest("No score for this installation")
        }
        let (config, sample) = try project(model, declaration, grid: example, device: "CPU", id: UUID(), budget: nil)
        let inventory = try SingingModelInventory.inspect(sample, configuration: config)
        let bytes = try SingingEngine.checkPins(inventory, declaration: declaration)
        try inventory.confirmUnchanged(cancellable: true)
        let seal = try inventory.protectedInputs.modelSeal(bank: inventory.bankDirectory, vocoder: inventory.vocoderDirectory)
        return .init(seal: seal, retainedBytes: bytes,
                     requiredFreeBytes: 0, needsCopy: false)
    }

    private func bind(_ job: EngineJob, _ d: EngineDeclaration) throws -> (SingingBackendConfiguration, SingingJob) {
        let call = job.invocation
        guard call.modelID == d.id, call.task == .music, call.inputs.count == 1,
              let notes = call.inputs["notes"], notes.count == 1, case .text(let data) = notes[0],
              case .text(let device) = call.parameters["device"] ?? .text("CPU") else {
            throw InferenceFailure.invalidRequest("No editable score")
        }
        _ = try call.reservedTaskName(under: root, owner: job.id)
        let grid = try JSONDecoder().decode(MelodyGrid.self, from: Data(data.utf8))
        return try project(job.model, d, grid: grid, device: device, id: job.id, budget: job.memoryBudgetBytes)
    }

    func estimate(_ job: EngineJob, declaration: EngineDeclaration) async throws -> [EngineEstimate] {
        let (config, score) = try bind(job, declaration)
        let backend = try SingingBackend(configuration: config)
        return [.init(method: nil, version: 1, resources: try await backend.estimate(score))]
    }

    func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                 emit: @escaping EngineEmitter) async throws -> EngineInspection {
        throw InferenceFailure.invalidRequest("A score uses the verified installation directly")
    }

    func run(_ job: EngineJob, declaration: EngineDeclaration, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        let (config, score) = try bind(job, declaration)
        let name = try job.invocation.reservedTaskName(under: root, owner: job.id)
        guard current == nil, job.model.installationID != nil else {
            throw InferenceFailure.invalidRequest("No exclusive score installation")
        }
        let service = try SingingBackend(configuration: config)
        current = service
        rendering = true
        do {
            let result = try await service.execute(score, workspace: name, accessRoot: resources.accessRoot,
                                                   expectedSeal: job.seal, emit: emit)
            try resources.confirmUnchanged()
            await finish()
            return result
        } catch {
            await finish()
            throw error
        }
    }

    private func finish() async {
        rendering = false
        if releasePending { await release() }
    }

    func release() async {
        guard let service = current, !releasing else { return }
        guard !rendering else { releasePending = true; return }
        releasing = true
        await service.release()
        releasing = false
        releasePending = false
        current = nil
    }
}
