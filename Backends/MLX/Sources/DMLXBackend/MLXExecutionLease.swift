import DInference
import Foundation

/// MLX allocator settings and its default streams are process-wide. This gate covers all
/// text and image backend instances through release, including instances in different runtimes.
/// It cannot coordinate unrelated legacy/third-party MLX callers in the same process.
package actor MLXExecutionLease {
    package static let shared = MLXExecutionLease()
    private var owner: (id: UUID, preparingModel: Bool)?

    package func acquire(_ token: UUID, preparingModel: Bool = false) throws {
        if let owner {
            throw InferenceFailure.executionBusy(preparingModel: owner.preparingModel)
        }
        owner = (token, preparingModel)
    }

    package func relinquish(_ token: UUID) {
        if owner?.id == token { owner = nil }
    }
}
