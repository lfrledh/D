import DInference
import Foundation

public struct MLXImageBackendConfiguration: Sendable {
    /// Existing, host-owned local directory. Each execution creates its own unique child.
    public let artifactDirectory: URL
    public let cacheLimitBytes: Int
    public let profile: ImageExecutionProfile
    public let memoryLimitBytes: Int?
    public init(artifactDirectory: URL, cacheLimitBytes: Int = 256 * 1024 * 1024,
                profile: ImageExecutionProfile = .verified512, memoryLimitBytes: Int? = nil) {
        self.artifactDirectory = artifactDirectory.standardizedFileURL
        self.cacheLimitBytes = cacheLimitBytes
        self.profile = profile
        self.memoryLimitBytes = memoryLimitBytes
    }

    package func allocatorMemoryLimit(estimatedPeakBytes: UInt64) throws -> Int {
        if let memoryLimitBytes { return memoryLimitBytes }
        guard estimatedPeakBytes <= UInt64(Int.max) else {
            throw InferenceFailure.invalidRequest("The image allocator limit exceeds platform Int capacity.")
        }
        return Int(estimatedPeakBytes)
    }
}
