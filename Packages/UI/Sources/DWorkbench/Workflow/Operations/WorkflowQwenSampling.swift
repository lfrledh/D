import Foundation

public enum WorkflowQwenSampling {
    public static let keys = ["temperature", "topP", "topK", "minP", "presencePenalty", "repetitionPenalty"]

    // The editor needs to coordinate focus only on forms with a sampling preset.
    // Resolve the set once instead of constructing a preset per field and redraw.
    private static let samplingProfiles: Set<String> = {
        let entries = WorkflowModelRoutes.catalogEntries.filter { $0.workflowProfileID != nil }
        return Set(Dictionary(grouping: entries, by: { $0.workflowProfileID }).compactMap { profile, rows in
            guard let profile, recommended(operationID: profile, thinking: true) != nil, rows.allSatisfy({ entry in
                guard let schema = entry.installationDeclaration?.tasks.first(where: { $0.task == .text })
                else { return false }
                return Set(keys).isSubset(of: Set(schema.parameters.map(\.id)))
            }) else { return nil }
            return profile
        })
    }()

    public static func supportsSamplingPanel(_ operationID: String) -> Bool {
        samplingProfiles.contains(operationID)
    }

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
