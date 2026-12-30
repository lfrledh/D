import DInference
import Foundation

public enum WorkflowTextSampling {
    public static let keys = EngineTaskSchema.Sampling.keys
    public static func outputLimitField(_ node: WorkflowNode) -> String {
        node.parameters["maximumOutput"] != nil ? "maximumOutput" : "maximumOutputTokens"
    }

    static func shared(_ schemas: [EngineTaskSchema?]) -> EngineTaskSchema.Sampling? {
        guard let first = schemas.first ?? nil, let profile = first.recommendedSampling,
              schemas.allSatisfy({ $0?.task == .text && $0?.recommendedSampling == profile }) else { return nil }
        return profile
    }

    private static let profiles: [String: [EngineTaskSchema?]] = {
        let entries = WorkflowModelRoutes.catalogEntries.filter { $0.workflowProfileID != nil }
        return Dictionary(grouping: entries, by: { $0.workflowProfileID ?? "" }).mapValues { rows in
            rows.map { $0.installationDeclaration?.tasks.first { $0.task == .text } }
        }
    }()

    private static func schemas(_ id: String) -> [EngineTaskSchema?] {
        if let route = DeclaredModel.route(id) { return [route.schema] }
        return profiles[id] ?? []
    }
    public static func reservesAnswerQuarter(_ id: String) -> Bool {
        let rows = schemas(id)
        return !rows.isEmpty && rows.allSatisfy { $0?.task == .text && $0?.zeroThinkingBudget == .reserveAnswerQuarter }
    }
    public static func supportsSamplingPanel(_ operationID: String) -> Bool {
        shared(schemas(operationID)) != nil
    }
    public static func usesThinking(_ parameters: [String: WorkflowScalar]) -> Bool {
        let value = parameters["thinking"]
        return value?.flag ?? (value?.string != "off")
    }
    public static func recommended(operationID: String, thinking: Bool) -> [String: WorkflowScalar]? {
        guard let profile = shared(schemas(operationID)) else { return nil }
        return project(profile, thinking: thinking)
    }
    static func project(_ profile: EngineTaskSchema.Sampling, thinking: Bool) -> [String: WorkflowScalar]? {
        let values = thinking ? profile.thinking : profile.ordinary
        var result = [String: WorkflowScalar]()
        for key in keys {
            guard case .number(let number)? = values[key] else { return nil }
            if key == "topK" {
                guard let integer = Int(number.description) else { return nil }
                result[key] = .integer(integer)
            } else {
                guard let decimal = Double(number.description), decimal.isFinite else { return nil }
                result[key] = .decimal(decimal)
            }
        }
        return result
    }
}
