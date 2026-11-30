import Foundation

public struct WorkflowToolInputBinding: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var schema: WorkflowDataSchema
    public var sourceNode: UUID
    public var sourcePort: String
    public init(name: String, schema: WorkflowDataSchema, sourceNode: UUID, sourcePort: String) {
        self.name = name; self.schema = schema; self.sourceNode = sourceNode; self.sourcePort = sourcePort
    }
}
public struct WorkflowToolExtraction: Sendable {
    public var graph: WorkflowGraph
    public var tool: WorkflowToolDefinition
    public var invocationID: UUID
}

/// Only transforms editable values. It never executes a node or publishes a media asset.
public enum WorkflowToolEditing {
    /// Initial form proposal from the actual output contract, not the displayed port kind.
    /// Unknown ports still require an explicit type choice; saved tools are never rewritten.
    public static func outputSchemaProposal(for node: WorkflowNode, port: String,
                                            registry: WorkflowRegistry, tools: [WorkflowToolDefinition]) -> WorkflowDataSchema? {
        guard let definition = registry.definition(for: node, tools: tools),
              definition.version == node.definitionVersion,
              definition.outputs.contains(where: { $0.id == port }) else { return nil }
        if case .invoke(let reference) = node.control {
            guard let tool = tools.first(where: { $0.id == reference.id && $0.version == reference.version }),
                  (try? WorkflowPlanCompiler.digest(tool)) == reference.digest else { return nil }
            return tool.graph.interface?.outputs.first { $0.name == port }?.schema
        }
        guard port == "output" else { return nil }
        for operation in [WorkflowTextOperations.textInput, WorkflowTextOperations.textTemplate] {
            if node.operationID == operation.definition.id && node.definitionVersion == operation.definition.version {
                return .asset(.text)
            }
        }
        if [WorkflowAssetContainer.previewID, WorkflowAssetContainer.filterID, WorkflowAssetContainer.sourceID].contains(node.operationID),
           let schema = node.dataConfiguration?.schema { return schema }
        if node.operationID == WorkflowAssetContainer.sourceID, let schema = node.dataConfiguration?.value?.schema { return schema }
        if node.operationID == "d.value.input" { return node.dataConfiguration?.value?.schema ?? node.dataConfiguration?.schema }
        if ["d.value.field", "d.control.human"].contains(node.operationID) { return node.dataConfiguration?.schema }
        if let reference = node.assetReference { return .asset(reference.kind) }
        return nil
    }

    public static func extract(_ graph: WorkflowGraph, selected: Set<UUID>, name: String,
                               inputs: [WorkflowToolInputBinding], outputs: [WorkflowNamedOutput],
                               tools: [WorkflowToolDefinition], registry: WorkflowRegistry = .standard,
                               registration: WorkflowToolRegistration? = nil) throws -> WorkflowToolExtraction {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 256 else {
            throw WorkflowIssue("名称不能为空或过长。", code: "workflow.language.tools.invalidName")
        }
        guard !selected.isEmpty else {
            throw WorkflowIssue("Select the nodes you want to combine first.", code: "workflow.language.tools.noSelection")
        }
        guard selected.isSubset(of: Set(graph.nodes.map(\.id))) else {
            throw WorkflowIssue("The selected nodes or workflow have changed.", code: "workflow.language.tools.selectionChanged")
        }
        guard !outputs.isEmpty else {
            throw WorkflowIssue("Select at least one output port.", code: "workflow.language.tools.noOutputs")
        }
        guard Set(inputs.map(\.name)).count == inputs.count, Set(outputs.map(\.name)).count == outputs.count else {
            throw WorkflowIssue("Conflicting input or output port information.", code: "workflow.language.tools.portConflict")
        }
        try registry.validate(graph, tools: tools)
        let incoming = graph.connections.filter { !selected.contains($0.sourceNode) && selected.contains($0.targetNode) }
        let outgoing = graph.connections.filter { selected.contains($0.sourceNode) && !selected.contains($0.targetNode) }
        guard inputs.allSatisfy({ item in incoming.contains { $0.sourceNode == item.sourceNode && $0.sourcePort == item.sourcePort } }),
              incoming.allSatisfy({ edge in inputs.filter { $0.sourceNode == edge.sourceNode && $0.sourcePort == edge.sourcePort }.count == 1 }),
              outputs.allSatisfy({ selected.contains($0.nodeID) }),
              outgoing.allSatisfy({ edge in outputs.contains { $0.nodeID == edge.sourceNode && $0.port == edge.sourcePort } }) else {
            throw WorkflowIssue("所有跨界连接必须在公开接口中明确映射；没有移除或猜测连接。", code: "workflow.issue.toolBoundaryMapping")
        }
        var body = WorkflowGraph(name: title, nodes: graph.nodes.filter { selected.contains($0.id) },
                                 connections: graph.connections.filter { selected.contains($0.sourceNode) && selected.contains($0.targetNode) },
                                 layout: graph.layout.filter { selected.contains($0.nodeID) })
        // A published parameter already inside the selection must first be made an explicit boundary.
        guard !body.nodes.contains(where: { $0.operationID == "d.value.input" && !($0.parameters["publicName"]?.string ?? "").isEmpty }) else {
            throw WorkflowIssue("选区包含已有公开输入；请使用完整流程另存工具，或把该输入留在选区外。", code: "workflow.issue.toolSelectionPublicInput")
        }
        for output in outputs {
            if let node = graph.nodes.first(where: { $0.id == output.nodeID }),
               let known = outputSchemaProposal(for: node, port: output.port, registry: registry, tools: tools),
               known != output.schema {
                throw WorkflowIssue("Output type differs from its source.", code: "workflow.language.tools.schemaMismatch")
            }
        }
        let fields = inputs.map { WorkflowRecordField($0.name, $0.schema) }
        try WorkflowDataSchema.record(fields).validateDefinition()
        for item in inputs {
            guard let source = graph.nodes.first(where: { $0.id == item.sourceNode }),
                  let port = registry.definition(for: source, tools: tools)?.outputs.first(where: { $0.id == item.sourcePort }),
                  !Set(port.kinds).isDisjoint(with: item.schema.portKinds),
                  let definition = registry.operation("d.value.input")?.definition else { throw WorkflowIssue("公开输入类型与边界端口不兼容。", code: "workflow.issue.toolInputTypeMismatch") }
            if let known = outputSchemaProposal(for: source, port: item.sourcePort, registry: registry, tools: tools),
               known != item.schema {
                throw WorkflowIssue("Input type differs from its source.", code: "workflow.language.tools.schemaMismatch")
            }
            var literal = definition.makeNode(); literal.title = item.name
            literal.parameters["publicName"] = .text(item.name); literal.dataConfiguration = .init(schema: item.schema)
            body.nodes.append(literal); body.layout.append(.init(nodeID: literal.id, x: 20, y: Double(body.nodes.count * 100)))
            for edge in incoming where edge.sourceNode == item.sourceNode && edge.sourcePort == item.sourcePort {
                body.connections.append(.init(sourceNode: literal.id, targetNode: edge.targetNode, targetPort: edge.targetPort))
            }
        }
        body.interface = .init(inputs: fields, outputs: outputs)
        let tool = WorkflowToolDefinition(name: title, graph: body, registration: registration)
        let available = tools + [tool]
        _ = try WorkflowPlanCompiler(registry: registry).compile(body, tools: available)
        guard let definition = registry.operation("d.control.invoke")?.definition else { throw WorkflowIssue("工具调用操作未注册。", code: "workflow.issue.toolCallUnregistered") }
        var call = definition.makeNode(); call.title = title
        call.control = .invoke(.init(id: tool.id, version: tool.version, digest: try WorkflowPlanCompiler.digest(tool)))
        call.dataConfiguration = .init(fields: fields)
        var result = graph; result.revision = UUID()
        result.nodes.removeAll { selected.contains($0.id) }; result.nodes.append(call)
        result.connections.removeAll { selected.contains($0.sourceNode) || selected.contains($0.targetNode) }
        result.layout.removeAll { selected.contains($0.nodeID) }; result.layout.append(.init(nodeID: call.id, x: 120, y: 120))
        for item in inputs { result.connections.append(.init(sourceNode: item.sourceNode, sourcePort: item.sourcePort, targetNode: call.id, targetPort: item.name)) }
        for edge in outgoing {
            guard let output = outputs.first(where: { $0.nodeID == edge.sourceNode && $0.port == edge.sourcePort }) else { throw WorkflowIssue("公开输出映射丢失。", code: "workflow.issue.toolOutputMappingMissing") }
            result.connections.append(.init(sourceNode: call.id, sourcePort: output.name, targetNode: edge.targetNode, targetPort: edge.targetPort))
        }
        if var interface = result.interface {
            for index in interface.outputs.indices where selected.contains(interface.outputs[index].nodeID) {
                let original = interface.outputs[index]
                guard let exposed = outputs.first(where: { $0.nodeID == original.nodeID && $0.port == original.port && $0.schema == original.schema }) else { throw WorkflowIssue("原流程公开输出必须保留。", code: "workflow.issue.toolOutputPreservation") }
                interface.outputs[index].nodeID = call.id; interface.outputs[index].port = exposed.name
            }
            result.interface = interface
        }
        try registry.validate(result, tools: available)
        return .init(graph: result, tool: tool, invocationID: call.id)
    }

    public static func editableCopy(of tool: WorkflowToolDefinition, suffix: String = "· Editable copy") -> WorkflowGraph {
        var graph = tool.graph; graph.id = UUID(); graph.revision = UUID(); graph.name = tool.name + " " + suffix
        // Graph-local identities do not identify invocation instances; run addresses disambiguate them.
        return graph
    }
}
