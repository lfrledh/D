import DInference

/// A media contract is selected by the signed recipe. Never infer it from
/// the actual tracks: a missing soundtrack must not turn into a silent recipe.
public struct VideoOutputInspectionPolicy: Sendable, Equatable {
    public let modelID: String
    public let requiredAudioSampleRate: Int?

    init(modelID: String, output: [String: TextJSONValue]) throws {
        self.modelID = modelID
        guard case .bool(let audio)? = output["audio"] else {
            throw InferenceFailure.invalidRequest("Missing video policy")
        }
        if audio {
            guard case .int(let rate)? = output["sampleRate"], let hz = Int(exactly: rate),
                  VideoAudioTrackMetadata.supportsAAC(rate: hz, channels: 2) else {
                throw InferenceFailure.invalidRequest("Missing or invalid audio policy")
            }
            requiredAudioSampleRate = hz
        } else {
            guard output["sampleRate"] == nil else {
                throw InferenceFailure.invalidRequest("Conflicting audio policy")
            }
            requiredAudioSampleRate = nil
        }
    }

    public static func resolve(for request: VideoRequest) throws -> Self {
        // Validate the archived revision, seed limits and options before
        // projecting its profile onto a signed output contract.
        let revision: String
        if let external = ExternalVideoExecutionProfile(rawValue: request.executionProfile.identifier) {
            try external.validate(request)
            revision = external.modelIdentity
        } else {
            let capability = VideoExecutionCapability.wan21
            try capability.validate(request)
            revision = capability.modelRevision
        }
        let matches = try DeclaredModel.catalog.get().models.filter {
            $0.executionRevision == revision && $0.tasks.contains { $0.task == .video }
        }
        guard matches.count == 1, let model = matches.first,
              let schema = model.tasks.first(where: { $0.task == .video }) else {
            throw VideoInspectionError.invalid("未知视频执行配方", presentationCode: "media.video.invalid.unknownVideoExecutionRecipe")
        }
        return try Self(modelID: model.id, output: schema.output)
    }
}

struct DeclaredVideoFormat {
    let width, height, frameCount: Int
    let frameRate: VideoFrameRate
    let policy: VideoOutputInspectionPolicy

    init(_ call: EngineInvocation, archived: WorkflowMediaOutput? = nil) throws {
        guard call.task == .video else { throw InferenceFailure.invalidRequest("Expected video request") }
        let output = try call.mediaOutput(archived: archived).output
        let denominator = try call.parameters["frameRateDenominator"].map { _ in
            try call.positive("frameRateDenominator")
        } ?? 1
        guard let n = try Int32(exactly: call.positive("frameRate")), let d = Int32(exactly: denominator) else {
            throw InferenceFailure.invalidRequest("Invalid video time base")
        }
        width = try call.positive("width")
        height = try call.positive("height")
        frameCount = try call.positive("frameCount")
        frameRate = .init(numerator: n, denominator: d)
        policy = try .init(modelID: call.modelID, output: output)
    }
}
