import DInference
import DRuntime
import Foundation

/// Explicit offline developer commands. Only the standalone tool supplies
/// these paths. They are never decoded from a model or a saved project.
package protocol EngineCommandProvider: EngineFactory {
    static var command: EngineCommand { get }
}

package enum EngineCommand: Sendable {
    package typealias Observe = @Sendable (MLXLifecycleEvent) async -> Void
    package typealias Cleanup = @Sendable () async throws -> Void
    case text(profile: ExecutionProfileReference, @Sendable (MLXBackendConfiguration, @escaping Observe) throws -> any InferenceBackend)
    case image(@Sendable (MLXImageBackendConfiguration, @escaping Observe) throws -> (any InferenceBackend, Cleanup))
    case video(revision: String, profile: ExecutionProfileReference,
               build: @Sendable (URL, URL, URL, UInt64, Double) throws -> any InferenceBackend)
    case audio(revision: String, profiles: Set<String>,
               build: @Sendable (URL, URL, URL, URL, URL, String, Bool, Double) throws -> any InferenceBackend)
}
