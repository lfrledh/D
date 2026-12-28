import DMLXBackend
import DInference
import Foundation

public typealias PitchAnalysisBackend = NativeEngineHost<PitchEngine>

public extension NativeEngineHost where Implementation == PitchEngine {
    static func validateModel(at directory: URL) throws -> ModelReference {
        try PitchEngine.validateModel(at: directory)
    }

    init(configuration: PitchBackendConfiguration) throws {
        let engine = try PitchEngine(configuration: configuration)
        try self.init(implementation: engine, id: PitchEngine.descriptor.id, directory: configuration.artifactDirectory,
                      mode: .subprocess) { request, models in
            guard case .pitch(let input) = request.input,
                  let spec = models.first(where: { $0.executionRevision == request.model.revision }) else {
                throw InferenceFailure.invalidRequest("Incorrect pitch input or installation")
            }
            return try spec.invocation(for: .pitch, inputs: ["audio": [.analysis(input)]],
                                       parameters: [:], outputDirectory: configuration.artifactDirectory)
        }
        guard descriptor == PitchEngine.descriptor else {
            throw InferenceFailure.inputIntegrityChanged("Pitch implementation version changed")
        }
    }
}
