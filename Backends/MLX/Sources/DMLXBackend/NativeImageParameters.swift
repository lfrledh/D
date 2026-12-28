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
        let references = try image.resolvedReferences()
        var ports: [String: [EngineInputValue]] = ["prompt": [.text(image.prompt)]]
        if !references.isEmpty { ports["references"] = references.map(EngineInputValue.rgb) }
        guard let scale = Decimal(string: String(image.guidanceScale), locale: Locale(identifier: "en_US_POSIX")),
              Float(scale.description) == image.guidanceScale else {
            throw InferenceFailure.invalidRequest("Guidance precision")
        }
        return try model.invocation(for: .image, inputs: ports, parameters: [
            "width": .number(Decimal(image.width)), "height": .number(Decimal(image.height)),
            "steps": .number(Decimal(image.steps)), "guidance": .number(scale),
            "seed": .number(Decimal(image.seed)), "executionProfile": .text(capability.profile.identifier)
        ], method: request.explicitLowMemoryMethod, outputDirectory: configuration.artifactDirectory)
    }

    /// This is the final set of arguments for the MLX functions, independent of
    /// the document/CLI representation and shared by estimation and execution.
    package static func arguments(_ call: EngineInvocation, residency: EngineResidency) throws -> ImageRequest {
        func integer(_ key: String) throws -> Int {
            guard case .number(let value)? = call.parameters[key], let n = Int(value.description) else {
                throw InferenceFailure.invalidRequest(key)
            }
            return n
        }
        guard call.task == .image, Set(call.inputs.keys).isSubset(of: ["prompt", "references"]),
              call.inputs["prompt"]?.count == 1, call.method == nil || call.method == .layered,
              case .text(let prompt)? = call.inputs["prompt"]?.first, let seed = call.seed,
              case .number(let scale)? = call.parameters["guidance"],
              let guidance = Float(scale.description), guidance.isFinite,
              case .text(let profile)? = call.parameters["executionProfile"],
              Set(call.parameters.keys) == ["width", "height", "steps", "guidance", "executionProfile"] else {
            throw InferenceFailure.invalidRequest("Invalid image arguments")
        }
        let references = try call.inputs["references"]?.map { item -> ImageReference in
            guard case .rgb(let value) = item else { throw InferenceFailure.invalidRequest("Expected frozen RGB") }
            return value
        }
        return try ImageRequest(prompt: prompt, width: integer("width"), height: integer("height"),
            steps: integer("steps"), guidanceScale: guidance, seed: seed,
            executionProfile: .init(identifier: profile), referenceImages: references,
            loadingStrategy: residency == .low ? .ssdLayered : .staged)
    }

    package static func executionProfileMetadata(_ profile: ExecutionProfileReference) -> [String: String] {
        ["imageExecutionProfile": profile.identifier,
         "imageExecutionProfileRevision": String(profile.revision)]
    }
}
