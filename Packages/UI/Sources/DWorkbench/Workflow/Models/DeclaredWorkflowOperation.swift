import DInference
import Foundation

@MainActor protocol WorkflowDeclaredExecuting: WorkflowOperationServices {
    func performDeclared(_ route: DeclaredModel, _ context: WorkflowExecutionContext) async throws -> WorkflowAssetReference
}

extension DeclaredModel {
    var category: QuickCategory {
        switch kind {
        case .text: .text
        case .image: .image
        case .video: .video
        case .music, .pitch: .audio
        }
    }

    var inputs: [WorkflowPortDefinition] {
        var ports: [WorkflowPortDefinition] = schema.inputs.sorted { $0.key < $1.key }.compactMap { key, port in
            let kind: WorkflowDataKind
            switch key {
            case "prompt", "lyrics", "text": kind = .text
            case "references", "images", "firstFrame", "lastFrame": kind = .image
            case "videos": kind = .video
            case "audio", "sourceAudio", "referenceAudio": kind = .audio
            case "files": kind = .document
            case "notes":
                if model.initialMelody != nil { return nil }
                kind = .notes
            case "chords": kind = .chords
            default: return nil // Messages and tools have typed, ordered JSON fields.
            }
            // Chat, comparison and replay freeze media in ordered lists, even
            // for an input with maximum one. Invocation still validates the count.
            let multi = kind != .document && ((port.maximum ?? 1) > 1 || (ordered && key == "images"))
            return .init(key, key, kinds: multi ? [kind, .list] : [kind],
                         required: port.required && kind != .text, assetListKind: multi ? kind : nil)
        }
        if acceptsScoreSources {
            ports.append(.init("pitch", "pitch", kinds: [.pitch, .record], required: false))
            ports.append(.init("lyrics", "lyrics", kinds: [.text], required: false))
        }
        return ports
    }

    var acceptsScoreSources: Bool {
        task == .music && model.initialMelody != nil && schema.inputs["notes"] != nil &&
            schema.inputs["pitch"] == nil && schema.inputs["lyrics"] == nil
    }

    func operation() throws -> WorkflowOperation {
        var fields = [WorkflowFieldDefinition("modelID", model.display.name, .text(multiline: false), .text(identity))]
        func field(_ id: String, _ value: String = "") {
            fields.append(.init(id, id, .text(multiline: true), .text(value)))
        }
        if task == .text {
            field("task")
            field("outputMode", "response")
            if ordered { field("messagesJSON") }
            if schema.inputs["tools"] != nil { field("toolsJSON") }
        }
        for key in ["prompt", "lyrics", "text"] where schema.inputs[key] != nil && task != .text { field(key) }
        if let initial = model.initialMelody, schema.inputs["notes"] != nil {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            field("notes", String(decoding: try encoder.encode(initial), as: UTF8.self))
        }
        let controls = try schema.parameters.map { try $0.field() }
        let selectors = Set(schema.conditions?.flatMap { $0.when.keys } ?? [])
        fields.insert(contentsOf: controls.filter { selectors.contains($0.id) }, at: 0)
        fields += controls.filter { !selectors.contains($0.id) }
        if let method = model.manualLowMemoryMethod {
            let low = method == .layered ? "ssdLayered" : "streaming"
            fields.append(.init("loadingStrategy", "memory.loading", .choice(["automatic", "resident", low]), .text("automatic")))
        }
        let definition = WorkflowOperationDefinition(id: id, title: model.display.name, detail: model.display.purposeKey,
            inputs: inputs, outputs: [.init("output", model.display.name, kinds: [output])],
            fields: fields, modelKind: kind, quickCategory: category)
        return WorkflowOperation(definition: definition, validate: { node in
            _ = try parameters(node)
        }) { context, services in
            guard let host = services as? any WorkflowDeclaredExecuting else {
                throw InferenceFailure.unknownBackend(model.engine.id)
            }
            return .outputs(try await outputs(host.performDeclared(self, context), host: host))
        }
    }

    /// Both initial execution and a save-only retry must retain interrupted text as partial.
    @MainActor func outputs(_ ref: WorkflowAssetReference, host: any WorkflowOperationServices) async throws -> [String: WorkflowValue] {
        if task == .text { try await WorkflowLanguageOperations.requireCompleted(ref, services: host) }
        return ["output": .asset(ref)]
    }

    func parameters(_ node: WorkflowNode) throws -> [String: EngineScalar] {
        guard node.operationID == id, node.parameters["modelID"] == .text(identity) else {
            throw InferenceFailure.inputIntegrityChanged("Model binding changed")
        }
        let rules = schema.activeRules(for: node)
        let required = Set(rules.flatMap { $0.require ?? [] })
        let omitted = Set(rules.flatMap { $0.forbid ?? [] })
        var values = [String: EngineScalar]()
        for parameter in schema.parameters where !omitted.contains(parameter.id) {
            let thinkingSetting = (parameter.id == "thinkingBudget" && schema.zeroThinkingBudget != nil)
                || (parameter.id == "thinking" && (schema.zeroThinkingBudget != nil || schema.recommendedSampling != nil))
            // Omission and an explicit zero/false are different execution inputs.
            // Keep missing optional fields absent on older editor snapshots.
            if thinkingSetting, parameter.optional == true, node.parameters[parameter.id] == nil,
               !required.contains(parameter.id), !rules.contains(where: { $0.fixed?[parameter.id] != nil }) { continue }
            let value = try parameter.scalar(node.parameters[parameter.id])
            // Preserve dormant defaults on the editor, never supply a forbidden argument.
            let fixed = rules.compactMap { $0.fixed?[parameter.id] }.first
            if task == .text, parameter.id == "topP", case .number(let n) = fixed ?? value {
                let p = NSDecimalNumber(decimal: n).doubleValue
                try WorkflowLimits.positiveUnit(p, field: parameter.id, node: node)
                try WorkflowLimits.positiveUnit(Double(Float(p)), field: parameter.id, node: node)
            }
            if thinkingSetting || fixed != nil || value != parameter.default || required.contains(parameter.id) {
                values[parameter.id] = fixed ?? value
            }
        }
        return values
    }

    func check(_ binding: WorkflowModelBinding) throws {
        guard model.offered, binding.identity == identity, binding.backendID == model.engine.id,
              binding.operationID == id, binding.reference.revision == model.executionRevision,
              binding.reference.installationID != nil, binding.installationID != nil else {
            throw InferenceFailure.inputIntegrityChanged("Incompatible installation")
        }
    }

    func loadingSelection(_ node: WorkflowNode) -> InferenceLoadingSelection? {
        let strategy = node.parameters["loadingStrategy"]?.string ?? "automatic"
        return model.manualLowMemoryMethod == nil || strategy == "automatic" ? .automatic : nil
    }

    /// Rebuild the frozen arguments without touching paths from an old job.
    func invocation(_ node: WorkflowNode, inputs: [String: [EngineInputValue]], directory: URL) throws -> EngineInvocation {
        var values = inputs
        if model.initialMelody != nil, schema.inputs["notes"] != nil {
            guard let raw = node.parameters["notes"]?.string else { throw DIssue(code: "melody.unreadable") }
            let grid = try JSONDecoder().decode(MelodyGrid.self, from: Data(raw.utf8))
            guard grid.rows.contains(where: { !$0.rest && !$0.tie }) else { throw DIssue(code: "melody.unreadable") }
            for row in grid.rows where !row.rest && !row.tie && row.phonemes == nil {
                guard row.lyric.count == 1, row.lyric.unicodeScalars.first?.properties.isIdeographic == true,
                      !row.reading.isEmpty, MelodyGrid.key(row.reading).utf8.allSatisfy({ (97...122).contains($0) }) else {
                    throw DIssue(code: "melody.reading")
                }
            }
            guard try MelodyTimeline(grid).canRun else { throw DIssue(code: "melody.unreadable") }
            values["notes"] = [.text(raw)]
        }
        if ordered, let json = node.parameters["messagesJSON"]?.string, !json.isEmpty {
            let photos = try (values["images"] ?? []).map { item -> TextImageReference in
                guard case .image(let photo) = item else { throw InferenceFailure.invalidRequest("images") }
                return photo
            }
            if let messages = try WorkflowLanguageMessageForm.messages(json, images: photos, videos: []) {
                values.removeValue(forKey: "images")
                values["messages"] = messages.map(EngineInputValue.message)
            }
        }
        if let json = node.parameters["toolsJSON"]?.string, let tools = try WorkflowLanguageMessageForm.tools(json) {
            values["tools"] = tools.map(EngineInputValue.tool)
        }
        let arguments = try arguments(node, inputs: values)
        let strategy = node.parameters["loadingStrategy"]?.string ?? "automatic"
        let manual = model.manualLowMemoryMethod
        let selected = manual == nil || strategy == "automatic" || strategy == "resident" ? nil : manual
        return try model.invocation(for: task, inputs: values, parameters: arguments,
            method: selected, outputDirectory: directory)
    }
}

extension WorkflowOperationDefinition {
    /// Only expose an existing text field. Do not inject legacy parameters into
    /// a declaration or select an auxiliary input such as a negative prompt.
    public var quickPromptFieldID: String? {
        if fields.contains(where: { $0.id == "promptText" }) { return "promptText" }
        if fields.contains(where: { $0.id == "task" }) { return "task" }
        guard modelKind == .image || modelKind == .video,
              inputs.contains(where: { $0.id == "prompt" && $0.kinds.contains(.text) }),
              fields.contains(where: { $0.id == "prompt" }) else { return nil }
        return "prompt"
    }

    /// An explicit choice may start an incomplete draft. Automatic selection
    /// for text alone cannot satisfy an additional mandatory input.
    var acceptsPromptAlone: Bool {
        guard modelKind == .image, quickPromptFieldID != nil, !inputs.contains(where: \.required) else { return false }
        return DeclaredModel.route(id)?.schema.inputs.allSatisfy { key, port in
            key == "prompt" || !port.required
        } ?? true
    }

    var usesImageCandidates: Bool { modelKind == .image && outputs.contains { $0.kinds.contains(.images) } }
}

extension WorkflowExecutionContext {
    func checkPublicationOwner(_ owner: Self?) throws {
        guard let owner, owner.stepID == stepID, owner.node == node, owner.inputs == inputs, owner.address == address,
              owner.graphID == graphID else {
            throw DIssue("Different frozen call", code: "workflow.issue.noFrozenCallSave")
        }
    }
}
