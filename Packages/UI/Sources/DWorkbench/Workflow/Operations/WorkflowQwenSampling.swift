import Foundation

public enum WorkflowQwenSampling {
    public static let keys = ["temperature", "topP", "topK", "minP", "presencePenalty", "repetitionPenalty"]

    public static func usesThinking(_ parameters: [String: WorkflowScalar]) -> Bool {
        parameters["thinking"]?.string != "off"
    }

    public static func recommended(operationID: String, thinking: Bool) -> [String: WorkflowScalar]? {
        guard operationID == WorkflowModelRoutes.qwen35 || operationID == WorkflowModelRoutes.qwen38 else { return nil }
        let presence = thinking && operationID == WorkflowModelRoutes.qwen38 ? 0.0 : 1.5
        return ["temperature": .decimal(thinking ? 1 : 0.7), "topP": .decimal(thinking ? 0.95 : 0.8),
                "topK": .integer(20), "minP": .decimal(0), "presencePenalty": .decimal(presence),
                "repetitionPenalty": .decimal(1)]
    }
}
