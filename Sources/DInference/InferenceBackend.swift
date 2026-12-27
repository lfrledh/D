import Foundation

public struct BackendDescriptor: Sendable, Codable, Equatable {
    public let id: String
    public let version: String
    public let capabilities: Set<InferenceCapability>

    public init(id: String, version: String, capabilities: Set<InferenceCapability>) {
        self.id = id
        self.version = version
        self.capabilities = capabilities
    }
}

public struct ResourceEstimate: Sendable, Codable, Equatable {
    public enum Confidence: String, Sendable, Codable { case estimated, measured }
    public let peakBytes: UInt64
    public let confidence: Confidence
    /// Calibration hook: the per-model resident upper estimate is `peakBytes`;
    /// this additional reserve controls pressure monitoring, not fallback.
    /// Qwen's estimate producer (MLXQwenVLMBackend.estimate) supplies this only
    /// for a calibrated model/revision. Uncalibrated and layered requests use 0.
    public var safetyMarginBytes: UInt64 { recordedSafetyMarginBytes ?? 0 }

    // Quick checks a lossless JSON round trip before accepting a saved draft.
    // Missing in older records and explicitly zero in newer ones are distinct on disk.
    private let recordedSafetyMarginBytes: UInt64?

    public init(peakBytes: UInt64, confidence: Confidence = .estimated, safetyMarginBytes: UInt64 = 0) {
        self.peakBytes = peakBytes
        self.confidence = confidence
        self.recordedSafetyMarginBytes = safetyMarginBytes
    }

    public enum Fit: Sendable, Equatable { case comfortable, pressureMonitored, overBudget }
    public func fit(within budget: UInt64) -> Fit {
        guard peakBytes <= budget else { return .overBudget }
        // Subtraction avoids overflowing when a calibrated reserve is large.
        return safetyMarginBytes <= budget - peakBytes ? .comfortable : .pressureMonitored
    }

    private enum CodingKeys: String, CodingKey {
        case peakBytes, confidence
        case recordedSafetyMarginBytes = "safetyMarginBytes"
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.peakBytes == rhs.peakBytes && lhs.confidence == rhs.confidence
            && lhs.safetyMarginBytes == rhs.safetyMarginBytes
    }
}

/// A file reference avoids copying full-resolution media through the control/event plane.
/// The host owns artifact persistence; the backend must not delete returned artifacts in release().
public struct ArtifactReference: Sendable, Codable, Equatable {
    public let url: URL
    public let mediaType: String

    public init(url: URL, mediaType: String) {
        self.url = url
        self.mediaType = mediaType
    }
}

/// A real external-video transition, independent of the diffusion step count.
public enum VideoGenerationPhase: Codable, Sendable, Equatable {
    case loading, decoding, writing
}

public enum InferenceOutput: Codable, Sendable, Equatable {
    case stage(String)
    case measurement(name: String, value: Double)
    case textDelta(String)
    /// One atomic, append-only channel update. Raw includes control/tool text;
    /// text is only the safe display prefix. This is never a completed response.
    case textPartial(raw: String, reasoning: String, text: String)
    case progress(completed: Int, total: Int)
    case videoPhase(VideoGenerationPhase)
    case preview(ArtifactReference)
    case artifact(ArtifactReference)

    /// Consumers of plain prose must never substitute raw or reasoning text.
    public var safeTextDelta: String? {
        switch self {
        case .textDelta(let text), .textPartial(_, _, let text): text
        default: nil
        }
    }
}

public struct InferenceResult: Sendable, Codable, Equatable {
    public let artifacts: [ArtifactReference]
    public let metadata: [String: String]
    public let textResponse: TextResponse?

    public init(artifacts: [ArtifactReference] = [], metadata: [String: String] = [:],
                textResponse: TextResponse? = nil) {
        self.artifacts = artifacts
        self.metadata = metadata
        self.textResponse = textResponse
    }
}

/// All calls for one submitted run are serialized by the runtime, including cleanup.
/// A backend instance belongs to ONE runtime; sharing it between runtimes needs its own exclusion.
public protocol InferenceBackend: Sendable {
    var descriptor: BackendDescriptor { get }

    /// Must not load model weights or begin inference. Include weights, workspace and cache in peakBytes.
    func estimate(_ request: InferenceRequest) async throws -> ResourceEstimate

    /// Return only when ALL inference work has stopped, including internal tasks and GPU work.
    /// Propagate cancellation into any owned unstructured tasks and await their termination.
    /// Await emit, propagate its errors, and never retain or call it after execute returns.
    func execute(
        _ request: InferenceRequest,
        emit: @escaping @Sendable (InferenceOutput) async throws -> Void
    ) async throws -> InferenceResult

    /// Idempotent cleanup, including partial load/error/cancel. Must complete despite task cancellation.
    /// First version releases per-run resources instead of keeping an unbudgeted model cache.
    func release() async
}
