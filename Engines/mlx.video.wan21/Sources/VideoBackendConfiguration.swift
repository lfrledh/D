import DMLXBackend
import DInference
import Foundation

public struct VideoBackendConfiguration: Sendable {
    public static let revision = VideoExecutionCapability.wan21.modelRevision
    public static let profile = VideoExecutionCapability.wan21.profile
    public let pythonExecutable: URL
    public let providerScript: URL
    public let artifactDirectory: URL
    /// MLX graph-evaluation guideline; not an RSS/physical-memory hard cap.
    public let memoryLimitBytes: UInt64
    public let timeoutSeconds: Double
    public let cancellationGraceSeconds: Double
    public let accessBootstrapRoot: URL?
    public let confirmDeployment: (@Sendable () throws -> Void)?

    public init(pythonExecutable: URL, providerScript: URL,
                artifactDirectory: URL, memoryLimitBytes: UInt64, timeoutSeconds: Double = 3600,
                cancellationGraceSeconds: Double = 30, accessBootstrapRoot: URL? = nil,
                confirmDeployment: (@Sendable () throws -> Void)? = nil) {
        self.pythonExecutable = pythonExecutable; self.providerScript = providerScript
        self.artifactDirectory = artifactDirectory
        self.memoryLimitBytes = memoryLimitBytes; self.timeoutSeconds = timeoutSeconds
        self.cancellationGraceSeconds = cancellationGraceSeconds
        self.accessBootstrapRoot = accessBootstrapRoot
        self.confirmDeployment = confirmDeployment
    }

    static func validate(_ value: VideoRequest) throws {
        try VideoExecutionCapability.wan21.validate(value)
    }

    static func estimate(_ value: VideoRequest) throws -> UInt64 {
        try VideoExecutionCapability.wan21.estimatedPeakBytes(for: value)
    }
}

struct VideoWireRequest: Encodable {
    let schemaVersion = 1
    let runID: String
    let profile = VideoBackendConfiguration.profile.identifier
    let revision = VideoBackendConfiguration.revision
    let prompt: String
    let negativePrompt: String
    let width: Int
    let height: Int
    let frameCount: Int
    let fpsNumerator: Int32
    let fpsDenominator: Int32
    let steps: Int
    let guidanceScale: Float
    let shift: Float
    let seed: UInt64
    let memoryLimitBytes: UInt64
    let streamWeights: Bool?

    init(id: UUID, video: VideoRequest, memoryLimitBytes: UInt64) {
        runID = id.uuidString.lowercased(); prompt = video.prompt; negativePrompt = video.negativePrompt
        width = video.width; height = video.height; frameCount = video.frameCount
        fpsNumerator = video.frameRate.numerator; fpsDenominator = video.frameRate.denominator
        steps = video.steps; guidanceScale = video.guidanceScale; shift = video.scheduleShift
        seed = video.seed; self.memoryLimitBytes = memoryLimitBytes
        streamWeights = video.adapterOptions == .wan(streamWeights: true) ? true : nil
    }
}

extension VideoExecutionCapability {
    /// Resident T5/DiT still require their original full-weight allowance.
    func estimatedPeakBytes(for value: VideoRequest) throws -> UInt64 {
        max(13 * 1024 * 1024 * 1024, try estimatedDecoderPeakBytes(for: value))
    }

    /// FP32 native 3-D convolution with materialized temporal caches. The
    /// 832x480 and 512x512 representatives were measured through all five
    /// temporal chunks; other resolutions and longer requests stay conservative.
    /// This is an admission estimate, not the process RSS or an allocation cap.
    func estimatedDecoderPeakBytes(for value: VideoRequest) throws -> UInt64 {
        try validate(value)
        let pixels = UInt64(value.width) * UInt64(value.height)
        let calibrated = ((value.width == 832 && value.height == 480) ||
                          (value.width == 512 && value.height == 512)) && value.frameCount <= 17
        let bytesPerPixel: UInt64 = calibrated ? 28 * 1024 : 4 * 384 * 4 * 8
        let (workspace, overflow) = pixels.multipliedReportingOverflow(by: bytesPerPixel)
        let (decoder, extraOverflow) = workspace.addingReportingOverflow(1024 * 1024 * 1024)
        guard !overflow, !extraOverflow else { throw InferenceFailure.invalidResourceEstimate }
        return decoder
    }
}
