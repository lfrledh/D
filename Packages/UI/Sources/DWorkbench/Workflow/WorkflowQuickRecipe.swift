import DInference
import Foundation

/// Recipe identity pins the user's selection and its executable installation separately.
/// No file paths, permissions or model bytes are copied into the graph.
struct QuickRecipeInstallation: Codable, Equatable, Sendable {
    let identity: String
    let selected: UUID
    let executable: UUID
    let revision: String

    static func execution(for request: InferenceRequest, in records: [InferenceExecutionRecord]) throws -> UUID {
        guard let original = request.model.installationID else { throw QuickRecipeFailure.incompleteParameters }
        let completed = records.filter { $0.requestID == request.id && $0.state == .completed }
        guard !completed.isEmpty else { return original }
        guard completed.count == 1, let record = completed.first, record.model == request.model else {
            throw QuickRecipeFailure.incompleteParameters
        }
        guard let execution = record.executionModel, execution != request.model else { return original }
        guard let id = execution.installationID, execution.revision == request.model.revision,
              record.executionStarted == true, record.preparationIdentity?.isEmpty == false,
              record.method == request.explicitLowMemoryMethod || record.executionModelIdentityToken?.isEmpty == false
        else { throw QuickRecipeFailure.incompleteParameters }
        // Explicit selection goes straight to preparation, without an automatic plan seal.
        if let fixed = request.explicitLowMemoryMethod {
            guard record.explicitlySelected, record.method == fixed else { throw QuickRecipeFailure.incompleteParameters }
        }
        return id
    }
}

/// Non-presentational failures. The caller owns its selection and recovery UI.
public enum QuickRecipeFailure: Error, Sendable, Equatable {
    case targetChanged, notCollected, sourceUnavailable, incompleteParameters
    case missingInput, installationChanged, unsupportedOutput
}
