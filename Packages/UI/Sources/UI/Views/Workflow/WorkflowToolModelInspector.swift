import DWorkbench
import SwiftUI

struct WorkflowToolModelInspector: View {
    enum Content { case models([WorkflowToolModel]), unavailable }

    let controller: WorkflowController
    let call: WorkflowNode
    let content: Content
    let readOnly: Bool
    @Environment(\.dLanguageStore) private var language

    static func content(for call: WorkflowNode, controller: WorkflowController) -> Content? {
        guard case .invoke = call.control else { return nil }
        guard let rows = try? call.toolModels(tools: controller.tools, registry: controller.registry) else { return .unavailable }
        return rows.isEmpty ? nil : .models(rows)
    }

    static func technicalInformation(_ tool: WorkflowToolDefinition) -> String {
        let outputs = tool.graph.interface?.outputs.map { $0.nodeID.uuidString + "." + $0.port } ?? []
        return (outputs + tool.graph.nodes.map { $0.operationID + "\n" + $0.id.uuidString }).joined(separator: "\n")
    }

    var body: some View {
        WorkflowInspectorSection(workflowText(language, "canvas.tool.models")) {
            switch content {
            case .unavailable:
                Text(workflowText(language, "canvas.tool.unavailable")).foregroundStyle(.workbenchDetail)
            case .models(let models):
                ForEach(models) { row in
                    if let definition = controller.registry.definition(for: row.node) {
                        editor(row, definition: definition, target: controller.canvasInsertionTarget())
                    }
                }
            }
        }
    }

    @ViewBuilder private func editor(_ row: WorkflowToolModel, definition: WorkflowOperationDefinition,
                                     target: WorkflowCanvasInsertionTarget?) -> some View {
        let model = WorkflowInspectorModel(node: row.node, selection: controller.modelSelection(for: row.node))
        let title = model.fieldName(definition: definition, choices: controller.modelChoices, language: language)
        let choices = controller.modelChoices.filter(row.permits)
        let locked = readOnly || !controller.canEditCanvas || controller.isRunning || target == nil
        Text(row.node.title).font(.callout.weight(.medium))
        WorkbenchMenu(title) {
            WorkbenchMenuForEach(choices) { choice in
                let name = WorkbenchModelCard.selectedName(definition: definition, modelID: choice.id,
                    choices: choices, language: language) ?? choice.displayName
                WorkbenchMenuAction(name, checked: model.identity == choice.id) {
                    guard !locked, controller.modelChoices.contains(choice) else { return }
                    controller.editToolModel(row, in: call, at: target, key: "modelID", value: .text(choice.id))
                }
            }
        }
        .disabled(locked || !row.canChoose || choices.isEmpty)
        ModelAttributionLink(operationID: definition.id, modelID: model.identity)
        if let key = model.selection?.blockerCode { Text(workflowText(language, key)).foregroundStyle(.workbenchDetail) }
        if WorkflowModelRoutes.needsThinkingReset(row.node, selection: model.identity) {
            Button(workflowText(language, "workflow.thinking.resetUnsupported")) {
                controller.editToolModel(row, in: call, at: target, key: "thinking", value: .text("off"))
            }.disabled(locked)
        }
        ForEach(definition.fields) { field in
            if ["thinking", "maximumOutputTokens"].contains(field.id),
               WorkflowParameterPresentation.isVisible(field, node: row.node, selection: model.identity) {
                WorkflowFieldEditor(field: field, operationID: row.node.operationID, nodeID: row.node.id,
                    pendingTextFocus: .constant(nil), timingText: nil, modelIdentity: model.identity,
                    value: WorkflowParameterPresentation.value(field, node: row.node), readOnly: locked,
                    modelName: nil, onChange: { value in
                        guard !locked else { return }
                        controller.editToolModel(row, in: call, at: target, key: field.id, value: value)
                    })
            }
        }
    }
}
