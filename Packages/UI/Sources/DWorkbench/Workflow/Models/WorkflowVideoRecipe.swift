import DInference
import Foundation

/// A frozen adapter recipe, not a display-card parser or the visible page's state.
public struct WorkflowVideoRecipe: Sendable {
    public let profile: ExternalVideoExecutionProfile
    public var operationID: String { "d.video." + profile.rawValue }
    public var displayName: String {
        switch profile {
        case .h3BF16Full: "MiniMax H3 Base FL2VA · BF16"
        case .ltx23BF16Full: "LTX 2.3 dev · BF16"
        case .ltx23Q8GemmaQ4: "LTX 2.3 dev · Q8 / Gemma Q4"
        case .ltx25BF16Full: "LTX-2.5 dev · BF16"
        }
    }
    public init(profile: ExternalVideoExecutionProfile) { self.profile = profile }

    public static func isTimingField(_ id: String, operationID: String) -> Bool {
        if id == "frameRateDenominator" { return operationID == "d.video.generate" }
        guard id == "frameCount" || id == "frameRate" else { return false }
        return operationID == "d.video.generate" || ExternalVideoExecutionProfile.allCases.contains {
            WorkflowVideoRecipe(profile: $0).operationID == operationID
        }
    }

    public func request(node: WorkflowNode, prompt: String, seed: UInt64,
                        firstFrame: VideoFrameReference? = nil, lastFrame: VideoFrameReference? = nil) throws -> VideoRequest {
        let p = node.parameters
        guard let width = p["width"]?.integer, let height = p["height"]?.integer,
              let frames = p["frameCount"]?.integer, let steps = p["steps"]?.integer,
              let fps = p["frameRate"]?.integer, let numerator = Int32(exactly: fps),
              let fixedStream = p["streamWeights"]?.flag,
              let guidance = p["guidance"]?.decimal else {
            throw WorkflowIssue("视频节点缺少此模型的明确参数；不会改用另一配方。", code: "workflow.issue.videoExplicitParametersMissing")
        }
        let selection = p["memoryStrategySelection"]?.string ?? "fixed"
        guard ["fixed", "automatic"].contains(selection) else { throw WorkflowIssue("Unknown video memory strategy selection.", code: "workflow.validation.videoMemorySelectionUnknown") }
        let stream = selection == "automatic" ? false : fixedStream
        let options: VideoAdapterOptions
        if profile == .h3BF16Full {
            options = .h3(streamWeights: stream)
        } else {
            guard let stg = p["stg"]?.decimal else { throw WorkflowIssue("LTX 缺少 STG 参数。", code: "workflow.issue.ltxSTGMissing") }
            options = .ltx(streamWeights: stream, spatiotemporalGuidance: Float(stg))
        }
        let request = VideoRequest(prompt: prompt, negativePrompt: p["negativePrompt"]?.string ?? "",
            width: width, height: height, frameCount: frames, frameRate: .init(numerator: numerator),
            steps: steps, guidanceScale: Float(guidance), scheduleShift: 1, seed: seed,
            executionProfile: profile.reference, adapterOptions: options,
            firstFrame: firstFrame, lastFrame: lastFrame)
        try profile.validate(request)
        return request
    }
}

/// Static App registration of an existing operation implementation. Registration
/// does not load weights; a retained model-location lease covers the complete pack.
public struct WorkflowVideoAdapter: Sendable {
    public let profile: ExternalVideoExecutionProfile
    public var backendID: String { profile.backendID }
    public var modelIdentity: String { profile.modelIdentity }
    public let validateModel: @Sendable (URL) async throws -> ModelReference
    public init(profile: ExternalVideoExecutionProfile,
                validateModel: @escaping @Sendable (URL) async throws -> ModelReference) {
        self.profile = profile
        self.validateModel = validateModel
    }
}
