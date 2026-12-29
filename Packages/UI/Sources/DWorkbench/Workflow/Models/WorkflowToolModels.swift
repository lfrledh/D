import Foundation

/// A model field edit belongs to one invocation, not the published tool.
struct WorkflowToolModelEdit: Codable, Equatable, Sendable {
    let path: [WorkflowAddressComponent]
    var values: [String: WorkflowScalar]

    static func applying(_ call: WorkflowNode, to plan: WorkflowPlan, registry: WorkflowRegistry) throws -> WorkflowPlan {
        guard let edits = call.dataConfiguration?.modelEdits else { return plan }
        let invalid = DIssue("Tool model has changed.", nodeID: call.id, code: "workflow.controller.modelTargetChanged")
        guard case .invoke(let reference) = call.control, !edits.isEmpty, edits.count <= WorkflowPlanCompiler.maximumSteps else {
            throw invalid
        }
        var pending = [[WorkflowAddressComponent]: WorkflowToolModelEdit]()
        for edit in edits {
            guard !edit.values.isEmpty, pending.updateValue(edit, forKey: edit.path) == nil else { throw invalid }
        }
        let result = try WorkflowPlanBinding.mapping(plan, path: [.tool(reference)]) { path, node in
            guard let edit = pending.removeValue(forKey: path) else { return }
            guard let definition = registry.definition(for: node), let kind = definition.modelKind,
                  let previous = node.parameters["modelID"]?.string,
                  Set(edit.values.keys).isSubset(of: ["modelID", "thinking", "maximumOutputTokens"]) else { throw invalid }
            if let value = edit.values["modelID"] {
                guard let identity = value.string else { throw invalid }
                try WorkflowModelSelectionTarget(graphID: plan.graphID, nodeID: node.id, operationID: node.operationID,
                    kind: kind, previousIdentity: previous, canFollowDefault: node.selectedFromDefault == true)
                    .validateSelection(identity)
                if identity != previous {
                    node.recipeInstallation = nil
                    node.selectedFromDefault = true
                }
            }
            node.parameters.merge(edit.values) { _, value in value }
            guard let updated = registry.definition(for: node),
                  Set(edit.values.keys).isSubset(of: updated.fields.map(\.id)) else { throw invalid }
            if let value = edit.values["maximumOutputTokens"] {
                guard let count = value.integer, count > 0 else { throw invalid }
            }
            if edit.values["thinking"] == .text("on"), let selected = node.parameters["modelID"]?.string,
               !selected.isEmpty, !WorkflowModelRoutes.allowsThinkingField(for: node, selection: selected) { throw invalid }
            try registry.validate(node)
        }
        guard pending.isEmpty else { throw invalid }
        return result
    }
}

public struct WorkflowToolModel: Identifiable, Equatable, Sendable {
    public let id: [WorkflowAddressComponent]
    public let node: WorkflowNode
    public let kind: WorkflowModelKind
    public var canChoose: Bool { node.parameters["modelID"] == .text("") || node.selectedFromDefault == true }

    public func permits(_ choice: WorkflowModelChoice) -> Bool {
        choice.kind == kind && WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: choice.id)
    }
}

extension WorkflowNode {
    public func toolModels(tools: [WorkflowToolDefinition], registry: WorkflowRegistry) throws -> [WorkflowToolModel] {
        guard case .invoke(let reference) = control else { return [] }
        guard let tool = tools.first(where: { $0.id == reference.id && $0.version == reference.version }),
              try WorkflowPlanCompiler.digest(tool) == reference.digest else {
            throw DIssue("Tool mismatch.", code: "workflow.validation.toolDigestMismatch")
        }
        let source = try WorkflowPlanCompiler(registry: registry).compile(tool.graph, tools: tools)
        let body = try WorkflowToolModelEdit.applying(self, to: source, registry: registry)
        var rows = [WorkflowToolModel]()
        _ = WorkflowPlanBinding.mapping(body, path: [.tool(reference)]) { path, node in
            guard let kind = registry.definition(for: node)?.modelKind else { return }
            rows.append(.init(id: path, node: node, kind: kind))
        }
        return rows
    }

    mutating func setToolValue(_ value: WorkflowScalar, key: String, for row: WorkflowToolModel) {
        var data = dataConfiguration ?? .init()
        var edits = data.modelEdits ?? []
        if let i = edits.firstIndex(where: { $0.path == row.id }) {
            edits[i].values[key] = value
        } else {
            edits.append(.init(path: row.id, values: [key: value]))
        }
        data.modelEdits = edits
        dataConfiguration = data
    }
}

extension WorkflowController {
    public func editToolModel(_ row: WorkflowToolModel, in call: WorkflowNode, at target: WorkflowCanvasInsertionTarget?,
                              key: String, value: WorkflowScalar) {
        guard let target, target == canvasInsertionTarget(), let graph, canEditCanvas, !isRunning,
              graph.nodes.contains(call), selectedNode?.id == call.id else { return }
        do {
            var edited = call
            edited.setToolValue(value, key: key, for: row)
            _ = try edited.toolModels(tools: tools, registry: registry)
            if edited != call { updateNode(edited, in: graph.id) }
        } catch {
            reportIssue(error as? DIssue ?? DIssue(error.localizedDescription, code: "workflow.controller.modelTargetChanged"))
        }
    }
}
