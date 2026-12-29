import Foundation

/// Composition templates use normal editable graph records, not a second runner.
/// Pick an operation with the required ports, never grant access to an installation.
public enum WorkflowCombination: String, CaseIterable, Sendable {
    case poster, animatePhoto, narratedClip, subtitles

    public var titleKey: String {
        switch self {
        case .poster: "workflow.combination.poster"
        case .animatePhoto: "workflow.combination.animatePhoto"
        case .narratedClip: "workflow.combination.narratedClip"
        case .subtitles: "workflow.combination.subtitles"
        }
    }

    private func imageOperation(_ registry: WorkflowRegistry, choices: [WorkflowModelChoice]) -> String? {
        let available = registry.definitions.filter { definition in
            definition.modelKind == .image && WorkflowModelRoutes.offersOperation(definition.id)
                && definition.inputs.allSatisfy { !$0.required || $0.id == "prompt" }
                && definition.inputs.contains { $0.id == "prompt" && $0.kinds.contains(.text) }
                && definition.outputs.contains { port in
                    port.id == "output" && (port.kinds == [.image] ||
                        (port.kinds == [.images] && definition.fields.contains { $0.id == "count" }))
                }
        }
        let installed = Set(choices.filter { $0.kind == .image }.compactMap(WorkflowModelRoutes.operation(for:)))
        return (available.first { installed.contains($0.id) } ?? available.first)?.id
    }

    private func videoOperation(_ registry: WorkflowRegistry, choices: [WorkflowModelChoice]) -> String? {
        let available = registry.definitions.filter { definition in
            definition.modelKind == .video && WorkflowModelRoutes.offersOperation(definition.id)
                && definition.inputs.allSatisfy { !$0.required || ["prompt", "firstFrame"].contains($0.id) }
                && definition.inputs.contains { $0.id == "prompt" && $0.kinds.contains(.text) }
                && definition.inputs.contains { $0.id == "firstFrame" && $0.kinds.contains(.image) }
                && definition.outputs.contains { $0.id == "output" && $0.kinds.contains(.video) }
        }
        let installed = Set(choices.filter { $0.kind == .video }.compactMap(WorkflowModelRoutes.operation(for:)))
        return (available.first { installed.contains($0.id) } ?? available.first)?.id
    }

    private func musicOperation(_ registry: WorkflowRegistry, choices: [WorkflowModelChoice]) -> String? {
        let available = registry.definitions.filter { definition in
            definition.modelKind == .music && WorkflowModelRoutes.offersOperation(definition.id)
                && ModelCatalog.publicInventory.contains { row in
                    row.workflowProfileID == definition.id && row.availableDeclaration?.supportsScoring == true
                }
                && definition.inputs.allSatisfy { !$0.required || $0.id == "prompt" }
                && definition.inputs.contains { $0.id == "prompt" && $0.kinds.contains(.text) }
                && definition.outputs.contains { $0.id == "output" && $0.kinds.contains(.audio) }
        }
        let installed = Set(choices.filter { $0.kind == .music }.compactMap(WorkflowModelRoutes.operation(for:)))
        return (available.first { installed.contains($0.id) } ?? available.first)?.id
    }

    private func narrationOperation(_ registry: WorkflowRegistry) -> String? {
        registry.definitions.first { definition in
            definition.modelKind == .music && DeclaredModel.route(definition.id)?.task == .speech
                && WorkflowModelRoutes.offersOperation(definition.id)
                && definition.inputs.contains { $0.id == "text" && $0.kinds.contains(.text) }
                && definition.outputs.contains { $0.id == "output" && $0.kinds.contains(.audio) }
        }?.id
    }

    public func supported(in registry: WorkflowRegistry) -> Bool {
        switch self {
        case .poster:
            return imageOperation(registry, choices: []) != nil &&
                ["d.image.foreground", "d.image.layer", "d.image.addText"].allSatisfy {
                    registry.operation($0) != nil
                }
        case .animatePhoto:
            return videoOperation(registry, choices: []) != nil && musicOperation(registry, choices: []) != nil
                && registry.operation("d.video.score") != nil
        case .narratedClip:
            return narrationOperation(registry) != nil && videoOperation(registry, choices: []) != nil &&
                imageOperation(registry, choices: []) != nil && registry.operation("d.video.score") != nil
        case .subtitles: return registry.operation("d.audio.transcribe") != nil
        }
    }

    func graph(in registry: WorkflowRegistry, choices: [WorkflowModelChoice],
               text: (String, String) -> String) throws -> WorkflowGraph {
        var nodes: [WorkflowNode] = []
        var edges: [WorkflowConnection] = []
        var layout: [WorkflowLayout] = []
        func make(_ id: String?, _ column: Int, _ row: Int = 0,
                  _ fields: [String: WorkflowScalar] = [:]) throws -> WorkflowNode {
            guard let id, let definition = registry.operation(id)?.definition else {
                throw DIssue(code: "workflow.issue.exampleOperationMissing", arguments: ["operationID": id ?? rawValue])
            }
            var node = definition.makeNode(creationText: text)
            node.title = text("workflow.operation." + id + ".title", definition.title)
            for (key, value) in fields { node.parameters[key] = value }
            nodes.append(node)
            layout.append(.init(nodeID: node.id, x: Double(column) * 364, y: Double(row) * 650))
            return node
        }
        func wire(_ source: WorkflowNode, _ destination: WorkflowNode, _ port: String = "input",
                  from output: String = "output") {
            edges.append(.init(sourceNode: source.id, sourcePort: output, targetNode: destination.id, targetPort: port))
        }
        func prompt(_ key: String, _ row: Int) throws -> WorkflowNode {
            try make("d.text.input", 0, row, ["text": .text(text(key, ""))])
        }
        // Single-image declarations connect directly. Collections need a frozen selection.
        func singleImage(_ input: WorkflowNode, _ row: Int) throws -> WorkflowNode {
            let operation = imageOperation(registry, choices: choices)
            let single = operation.flatMap { registry.operation($0)?.definition.outputs.first { $0.id == "output" } }?.kinds == [.image]
            let generate = try make(operation, 1, row, single ? [:] : ["count": .integer(1)])
            wire(input, generate, "prompt")
            if single { return generate }
            let list = try make("d.value.candidates", 2, row)
            let select = try make("d.value.select", 3, row, ["method": .text("index"), "index": .integer(1)])
            wire(generate, list)
            wire(list, select, from: "successful")
            return select
        }
        switch self {
        case .poster:
            let photo = try make("d.asset.reference", 0)
            let foreground = try make("d.image.foreground", 1)
            let background = try singleImage(prompt("workflow.combination.background", 1), 1)
            let layer = try make("d.image.layer", 4)
            let caption = try make("d.image.addText", 5)
            wire(photo, foreground)
            wire(foreground, layer, "foreground")
            wire(background, layer)
            wire(layer, caption)
            wire(caption, try make(WorkflowAssetContainer.previewID, 6, 0, ["kind": .text("image")]))
        case .subtitles:
            // Both the transcript and SRT stay selectable on the same final step.
            let recording = try make("d.asset.reference", 0)
            wire(recording, try make("d.audio.transcribe", 1))
        case .animatePhoto, .narratedClip:
            let narrate = self == .narratedClip
            let first = narrate ? try singleImage(prompt("workflow.combination.scene", 0), 0) : try make("d.asset.reference", 0)
            let column = narrate ? 4 : 1
            let video = try make(videoOperation(registry, choices: choices), column)
            wire(try prompt("workflow.combination.motion", 2), video, "prompt")
            let description = try prompt(narrate ? "workflow.combination.narration" : "workflow.combination.music", 1)
            let audio = try make(narrate ? narrationOperation(registry) : musicOperation(registry, choices: choices), 1, 1)
            let mix = try make("d.video.score", column + 1, 0, ["original": .decimal(0), "volume": .decimal(1)])
            wire(first, video, "firstFrame")
            wire(description, audio, narrate ? "text" : "prompt")
            wire(video, mix)
            wire(audio, mix, "music")
            wire(mix, try make(WorkflowAssetContainer.previewID, column + 2, 0, ["kind": .text("video")]))
        }
        let graph = WorkflowGraph(name: text(titleKey, rawValue), nodes: nodes, connections: edges, layout: layout)
        try registry.validate(graph)
        return graph
    }
}
