import Foundation
import DInference

package enum NativeImageParameters {
    package static func project(_ request: InferenceRequest, models: [EngineDeclaration], defaultRevision: String,
                        configuration: MLXImageBackendConfiguration) throws -> EngineInvocation {
        guard case .image(let image) = request.input else {
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        let revision = request.model.revision ?? defaultRevision
        guard let model = models.first(where: { $0.revision == revision && $0.offered }) else {
            throw InferenceFailure.invalidRequest("Unsupported image model revision.")
        }
        let capability = try configuration.profile.resolvedCapability(for: image)
        return try model.imageInvocation(image, resolved: capability.profile, directory: configuration.artifactDirectory)
    }

    /// This is the final set of arguments for the MLX functions, independent of
    /// the document/CLI representation and shared by estimation and execution.
    package static func arguments(_ call: EngineInvocation, residency: EngineResidency) throws -> ImageRequest {
        try call.imageArguments(residency: residency)
    }

    package static func executionProfileMetadata(_ profile: ExecutionProfileReference) -> [String: String] {
        ["imageExecutionProfile": profile.identifier,
         "imageExecutionProfileRevision": String(profile.revision)]
    }
}
