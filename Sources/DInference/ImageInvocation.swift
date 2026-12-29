import Foundation

/// Shared wire projection for image schemas with a frozen RGB reference list.
/// A job's installation and destination are supplied by the lease holder.
public extension EngineDeclaration {
    func imageInvocation(_ image: ImageRequest, resolved profile: ExecutionProfileReference,
                         directory: URL) throws -> EngineInvocation {
        guard profile.revision == 1, image.executionProfile == nil || image.executionProfile == profile else {
            throw InferenceFailure.invalidRequest("Image profile mismatch")
        }
        let references = try image.resolvedReferences()
        var ports: [String: [EngineInputValue]] = ["prompt": [.text(image.prompt)]]
        if !references.isEmpty { ports["references"] = references.map(EngineInputValue.rgb) }
        guard let scale = Decimal(string: String(image.guidanceScale), locale: Locale(identifier: "en_US_POSIX")),
              Float(scale.description) == image.guidanceScale else {
            throw InferenceFailure.invalidRequest("Guidance precision")
        }
        let result = try invocation(for: .image, inputs: ports, parameters: [
            "width": .number(Decimal(image.width)), "height": .number(Decimal(image.height)),
            "steps": .number(Decimal(image.steps)), "guidance": .number(scale),
            "seed": .number(Decimal(image.seed)), "executionProfile": .text(profile.identifier)
        ], method: image.loadingStrategy == .ssdLayered ? .layered : nil, outputDirectory: directory)
        guard result.seed == image.seed, result.inputs == ports,
              result.parameters["guidance"] == .number(scale) else {
            throw InferenceFailure.inputIntegrityChanged("Image fields changed during projection")
        }
        return result
    }
}

public extension EngineInvocation {
    /// Estimation can try another residency. Document jobs have at most one
    /// reference and retain its single-source identity for recovery and export.
    func imageArguments(residency: EngineResidency, document: Bool = false) throws -> ImageRequest {
        try validate()
        func integer(_ key: String) throws -> Int {
            guard case .number(let value)? = self.parameters[key], let n = Int(value.description), n > 0 else {
                throw InferenceFailure.invalidRequest(key)
            }
            return n
        }
        guard self.task == .image, Set(self.inputs.keys).isSubset(of: ["prompt", "references"]),
              self.inputs["prompt"]?.count == 1, self.method == nil || self.method == .layered,
              case .text(let prompt)? = self.inputs["prompt"]?.first, let seed = self.seed,
              case .number(let scale)? = self.parameters["guidance"],
              let guidance = Float(scale.description), guidance.isFinite, guidance >= 0,
              Decimal(string: String(guidance), locale: Locale(identifier: "en_US_POSIX")) == scale,
              case .text(let profile)? = self.parameters["executionProfile"], !profile.isEmpty,
              Set(self.parameters.keys) == ["width", "height", "steps", "guidance", "executionProfile"] else {
            throw InferenceFailure.invalidRequest("Invalid image arguments")
        }
        let references = try self.inputs["references"]?.map { item -> ImageReference in
            guard case .rgb(let value) = item else { throw InferenceFailure.invalidRequest("Expected frozen RGB") }
            try value.validate()
            return value
        }
        guard references?.isEmpty != true, !document || (references?.count ?? 0) <= 1 else {
            throw InferenceFailure.invalidRequest("Invalid reference image count")
        }
        return try ImageRequest(prompt: prompt, width: integer("width"), height: integer("height"),
            steps: integer("steps"), guidanceScale: guidance, seed: seed,
            executionProfile: .init(identifier: profile), referenceImage: document ? references?.first : nil,
            referenceImages: document ? nil : references,
            loadingStrategy: residency == .low ? .ssdLayered : .staged)
    }
}

public extension InferenceInput {
    /// Portable recipe for a generated image. No file access or model lookup.
    func frozenImage() throws -> ImageRequest? {
        switch self {
        case .image(let image): return image
        case .declared(let call) where call.task == .image:
            return try call.imageArguments(residency: call.residency)
        default: return nil
        }
    }
}
