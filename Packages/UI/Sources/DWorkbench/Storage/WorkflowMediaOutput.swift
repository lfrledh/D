import DInference

/// Facts needed to inspect an existing work after its engine is removed.
/// A receipt carries no executable or authorization and cannot register a model.
struct WorkflowMediaOutput: Codable, Sendable, Equatable {
    let modelID: String
    let task: EngineTask
    let output: [String: TextJSONValue]
    let frameRate: Int64?
    let requiresFrames: Bool
}
