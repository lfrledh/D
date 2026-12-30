import Foundation

extension WorkflowRegistry {
    /// Project the graph, never the saved parameters. Unplugged chains stay
    /// unbound. Invalid edges and cycles remain the graph validator's concern.
    public func inferredContainerKinds(
        in graph: WorkflowGraph, tools: [WorkflowToolDefinition] = []
    ) -> [UUID: [WorkflowDataKind]] {
        let automatic = Set(graph.nodes.lazy.filter {
            WorkflowAssetContainer.hasSelectableInput($0.operationID) && $0.parameters["kind"] == .text("auto")
        }.map(\.id))
        guard !automatic.isEmpty else { return [:] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var incoming: [UUID: WorkflowConnection] = [:]
        for edge in graph.connections where automatic.contains(edge.targetNode) && edge.targetPort == "input" {
            incoming[edge.targetNode] = edge
        }
        var resolved: [UUID: [WorkflowDataKind]] = [:]
        var visited = Set<UUID>()
        for id in automatic {
            var cursor = id, chain: [UUID] = []
            var kinds: [WorkflowDataKind]?
            while visited.insert(cursor).inserted {
                chain.append(cursor)
                guard let edge = incoming[cursor], let source = nodes[edge.sourceNode] else { break }
                if automatic.contains(source.id), edge.sourcePort == "output" {
                    cursor = source.id
                    kinds = resolved[cursor]
                    continue
                }
                guard let definition = definition(for: source, tools: tools),
                      let output = definition.outputs.first(where: { $0.id == edge.sourcePort }) else { break }
                // Older language operations declare the union of all output modes.
                if definition.modelKind == .text, output.id == "output", output.kinds.contains(.text),
                   source.parameters["outputMode"] == .text("text") {
                    kinds = [.text]
                } else {
                    kinds = output.kinds.filter { $0 != .receipt }
                }
                break
            }
            if let kinds, !kinds.isEmpty {
                for member in chain { resolved[member] = kinds }
            }
        }
        return resolved
    }
}
