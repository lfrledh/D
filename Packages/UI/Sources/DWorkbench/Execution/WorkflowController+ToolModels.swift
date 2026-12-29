import Foundation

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
