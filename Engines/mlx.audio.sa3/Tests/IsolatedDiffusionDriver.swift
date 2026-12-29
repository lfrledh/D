@testable import DAdapterDiffusionAudioEngine
import DInference
@testable import DMLXBackend
import Foundation

/// Exercise the engine directly in isolated tests without changing the published
/// availability, the production catalog, or the signed registration policy.
struct IsolatedDiffusionDriver: Sendable {
    let engine: DiffusionAudioEngine
    let spec: EngineDeclaration
    let workspace: URL

    init(usingFixture: Bool = false, configuration: AudioBackendConfiguration) throws {
        engine = try .init(configuration: configuration)
        workspace = configuration.artifactDirectory
        let catalog = try MLXAudioBackend.catalog(id: DiffusionAudioEngine.descriptor.id, mode: .subprocess)
        guard let row = catalog.1.first(where: { $0.engine.config["profile"] == .string(configuration.profile.rawValue) }), row.offered else {
            throw InferenceFailure.invalidRequest("The control requires the registered profile")
        }
        if usingFixture {
            var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as! [String: Any]
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: configuration.modelManifest)) as! [String: Any]
            obj["files"] = manifest["files"]
            spec = try JSONDecoder().decode(EngineDeclaration.self, from: JSONSerialization.data(withJSONObject: obj))
        } else { spec = row }
    }

    private func job(_ request: InferenceRequest) async throws -> EngineJob {
        guard case .audio(let input) = request.input else { throw InferenceFailure.invalidRequest("Audio input required") }
        let call = try DiffusionAudioEngine.invocation(input, spec, workspace)
        let fact = try await engine.inspect(request.model, residency: call.residency, declaration: spec)
        let frozen = InferenceRequest(id: request.id, model: request.model, input: .declared(call),
                                      memoryBudgetBytes: request.memoryBudgetBytes ?? 12 * 1_073_741_824)
        return try EngineJob(request: frozen, declaration: spec, seal: fact.seal, access: .folder(request.model.directory))
    }

    func estimates(_ request: InferenceRequest) async throws -> [EngineEstimate] {
        try await engine.estimate(job(request), declaration: spec)
    }

    func execute(_ request: InferenceRequest, emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try await engine.run(job(request), declaration: spec, emit: emit)
    }

    func release() async { await engine.release() }
}
