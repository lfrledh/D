import DInference
@testable import DWorkbench

actor WorkspaceNoInference: InferenceEngine {
    private(set) var submissions = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions += 1
        throw DIssue("Presentation must not submit inference")
    }
}
