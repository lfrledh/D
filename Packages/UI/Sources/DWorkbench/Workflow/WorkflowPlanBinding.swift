import Foundation

/// Bind selected implementations into a compiled copy, preserving tool definition digests.
/// Only empty modelID fields are filled. No weight access or model lease occurs here.
public enum WorkflowPlanBinding {
    public static func identity(for operation: String, kind: WorkflowModelKind, defaults: [String: String]) -> String? {
        defaults["op:" + operation] ?? defaults[kind.rawValue]
    }
    public static func freeze(_ source: WorkflowPlan, defaults: [String: String], registry: WorkflowRegistry = .standard) throws -> WorkflowPlan {
        let supported = Set(WorkflowModelKind.allCases.map(\.rawValue))
            .union(registry.definitions.compactMap { $0.modelKind == nil ? nil : "op:" + $0.id })
        guard Set(defaults.keys).isSubset(of: supported),
              defaults.values.allSatisfy({ $0.utf8.count <= 4096 && !$0.contains("\0") }) else { throw DIssue("模型默认身份无效。", code: "workflow.issue.defaultModelIdentityInvalid") }
        return try mapping(source) { _, node in
            if let kind = registry.operation(node.operationID)?.definition.modelKind,
               node.parameters["modelID"]?.string == "" {
                node.parameters["modelID"] = .text(identity(for: node.operationID, kind: kind, defaults: defaults) ?? "")
            }
        }
    }

    // Paths address definitions once, not individual runtime iterations.
    static func mapping(_ source: WorkflowPlan, path: [WorkflowAddressComponent] = [],
                        _ transform: ([WorkflowAddressComponent], inout WorkflowNode) throws -> Void) rethrows -> WorkflowPlan {
        var result = source
        for i in result.steps.indices {
            let address = path + [.node(result.steps[i].id)]
            try transform(address, &result.steps[i].node)
            switch result.steps[i].kind {
            case .call: break
            case .branch(let predicate, let yes, let no):
                result.steps[i].kind = .branch(predicate: predicate,
                    then: try mapping(yes, path: address + [.branch(true)], transform),
                    otherwise: try mapping(no, path: address + [.branch(false)], transform))
            case .map(let body, let keepGoing):
                result.steps[i].kind = .map(body: try mapping(body, path: address, transform), continueOnFailure: keepGoing)
            case .loop(let body, let schema, let limit, let until):
                result.steps[i].kind = .loop(body: try mapping(body, path: address, transform),
                                             stateSchema: schema, maximumIterations: limit, until: until)
            case .invoke(let reference, let body):
                result.steps[i].kind = .invoke(reference: reference,
                    body: try mapping(body, path: address + [.tool(reference)], transform))
            }
        }
        return result
    }
}
