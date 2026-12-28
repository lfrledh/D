import DMLXBackend
import DInference
import Foundation

public typealias ExternalVideoBackend = NativeEngineHost<PackVideoEngine>

public extension NativeEngineHost where Implementation == PackVideoEngine {
    init(configuration: ExternalVideoBackendConfiguration) throws {
        let profile = configuration.profile
        let engine = try PackVideoEngine(configuration: configuration)
        try self.init(implementation: engine, id: PackVideoEngine.id, directory: configuration.artifactDirectory,
                      mode: .subprocess, deployment: .dedicated(id: profile.backendID, revision: profile.modelIdentity)) {
            request, models in
            guard case .video(let video) = request.input, request.model.revision == profile.modelIdentity,
                  let spec = models.first else {
                throw InferenceFailure.invalidRequest("External video request/model identity mismatch.")
            }
            try profile.validate(video)
            func number(_ value: Float) throws -> EngineScalar {
                guard let decimal = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")),
                      Float(decimal.description) == value else {
                    throw InferenceFailure.invalidRequest("Invalid numeric field")
                }
                return .number(decimal)
            }
            var inputs: [String: [EngineInputValue]] = ["prompt": [.text(video.prompt)]]
            if let source = video.firstFrame { inputs["firstFrame"] = [.frame(source)] }
            if let source = video.lastFrame { inputs["lastFrame"] = [.frame(source)] }
            var fields: [String: EngineScalar] = [
                "width": .number(Decimal(video.width)), "height": .number(Decimal(video.height)),
                "frameCount": .number(Decimal(video.frameCount)), "frameRate": .number(Decimal(video.frameRate.numerator)),
                "frameRateDenominator": .number(Decimal(video.frameRate.denominator)),
                "steps": .number(Decimal(video.steps)), "guidance": try number(video.guidanceScale),
                "seed": .number(Decimal(video.seed))
            ]
            if case .ltx(_, let value) = video.adapterOptions {
                fields["stg"] = try number(value)
                fields["negativePrompt"] = .text(video.negativePrompt)
            }
            return try spec.invocation(for: .video, inputs: inputs, parameters: fields,
                method: request.explicitLowMemoryMethod, outputDirectory: configuration.artifactDirectory)
        }
    }

    func validateModel(at directory: URL) async throws -> ModelReference {
        guard let spec = declarations.first else { throw InferenceFailure.invalidRequest("Missing video configuration") }
        return try await implementation.validateModel(at: directory, spec: spec)
    }
}

extension PackVideoEngine {
    static let registeredEngine = BackendDescriptor(id: "mlx.video.external", version: "1", capabilities: [.videoGeneration])
    static var id: String { registeredEngine.id }

    static func video(_ call: EngineInvocation, profile: ExternalVideoExecutionProfile, stream: Bool) throws -> VideoRequest {
        func scalar<T: LosslessStringConvertible>(_ key: String) throws -> T {
            guard case .number(let value) = call.parameters[key], let result = T(value.description) else {
                throw InferenceFailure.invalidRequest("Invalid video field: " + key)
            }
            return result
        }
        func frame(_ key: String) throws -> VideoFrameReference? {
            guard let values = call.inputs[key] else { return nil }
            guard values.count == 1, case .frame(let frame) = values[0] else {
                throw InferenceFailure.invalidRequest("Invalid frame")
            }
            return frame
        }
        guard call.task == .video, call.method == nil || call.method == .streaming,
              case .text(let prompt) = call.inputs["prompt"]?.first, let seed = call.seed else {
            throw InferenceFailure.invalidRequest("Incomplete video request")
        }
        let options: VideoAdapterOptions, negative: String
        if profile == .h3BF16Full {
            options = .h3(streamWeights: stream)
            negative = ""
        } else {
            guard case .text(let text) = call.parameters["negativePrompt"] else {
                throw InferenceFailure.invalidRequest("Missing negative prompt")
            }
            negative = text
            options = try .ltx(streamWeights: stream, spatiotemporalGuidance: scalar("stg"))
        }
        let video = try VideoRequest(prompt: prompt, negativePrompt: negative,
            width: scalar("width"), height: scalar("height"), frameCount: scalar("frameCount"),
            frameRate: .init(numerator: scalar("frameRate"), denominator: scalar("frameRateDenominator")),
            steps: scalar("steps"), guidanceScale: scalar("guidance"), scheduleShift: 1, seed: seed,
            executionProfile: profile.reference, adapterOptions: options,
            firstFrame: frame("firstFrame"), lastFrame: frame("lastFrame"))
        try profile.validate(video)
        return video
    }
}
