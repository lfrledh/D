import DInference
import DRuntime
import Foundation

/// Explicit offline developer commands. Only the standalone tool supplies
/// these paths. They are never decoded from a model or a saved project.
package protocol EngineCommandProvider: EngineFactory {
    static var command: EngineCommand { get }
}

/// Only the command entry point can issue this non-persisted authorization.
/// A project never grants itself access to a directory or impersonates an installation.
package protocol CommandBackend: InferenceBackend {
    func scoped(to directory: URL, declaration: EngineDeclaration) throws -> any InferenceBackend
}

package enum EngineCommand: Sendable {
    package typealias Observe = @Sendable (MLXLifecycleEvent) async -> Void
    package typealias Cleanup = @Sendable () async throws -> Void
    case text(@Sendable (MLXBackendConfiguration, @escaping Observe) throws -> any CommandBackend)
    case image(profiles: [ImageExecutionProfile], @Sendable (MLXImageBackendConfiguration, @escaping Observe) throws -> (any CommandBackend, Cleanup))
    case video(revision: String,
               build: @Sendable (URL, URL, URL, UInt64, Double) throws -> any CommandBackend)
    case audio(revision: String, profiles: Set<String>,
               build: @Sendable (URL, URL, URL, URL, URL, String, Bool, Double) throws -> any CommandBackend)
}
