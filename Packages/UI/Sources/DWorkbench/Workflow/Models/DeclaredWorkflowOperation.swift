import DInference
import Foundation

extension DeclaredModel {
    var category: QuickCategory {
        switch kind {
        case .text: .text
        case .image: .image
        case .video: .video
        case .music, .pitch: .audio
        }
    }

    private var inputs: [WorkflowPortDefinition] {
        schema.inputs.sorted { $0.key < $1.key }.compactMap { key, port in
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
            let multi = (port.maximum ?? 1) > 1 && kind != .document
            return .init(key, key, kinds: multi ? [kind, .list] : [kind],
                         required: port.required && kind != .text, assetListKind: multi ? kind : nil)
        }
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
            guard let host = services as? WorkflowServices else {
                throw InferenceFailure.unknownBackend(model.engine.id)
            }
            return .outputs(try await outputs(host.performDeclared(self, context), host: host))
        }
    }

    /// Both initial execution and a save-only retry must retain interrupted text as partial.
    @MainActor func outputs(_ ref: WorkflowAssetReference, host: WorkflowServices) async throws -> [String: WorkflowValue] {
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
            let value = try parameter.scalar(node.parameters[parameter.id])
            // Preserve dormant defaults on the editor, never supply a forbidden argument.
            let fixed = rules.compactMap { $0.fixed?[parameter.id] }.first
            if fixed != nil || value != parameter.default || required.contains(parameter.id) {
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

    private func frameDimensions(_ node: WorkflowNode) throws -> (width: Int, height: Int) {
        let fields = try parameters(node)
        func dimension(_ name: String) throws -> Int {
            let value = fields[name] ?? schema.parameters.first(where: { $0.id == name })?.default
            guard case .number(let number)? = value, let n = Int(number.description), n > 0 else {
                throw InferenceFailure.invalidRequest("Missing frame dimension: " + name)
            }
            return n
        }
        return try (dimension("width"), dimension("height"))
    }

    @MainActor func request(_ context: WorkflowExecutionContext, binding: WorkflowModelBinding,
                 host: WorkflowServices, directory: URL,
                 frames: inout [WorkflowServices.PreparedVideoFrame]) async throws -> InferenceRequest {
        let store = host.store
        try check(binding)
        let node = context.node
        var values = [String: [EngineInputValue]]()
        guard Set(context.inputs.keys).isSubset(of: inputs.map(\.id)) else {
            throw InferenceFailure.invalidRequest("Unknown port")
        }
        for port in inputs {
            try Task.checkCancellation()
            let text = port.kinds.contains(.text) ? node.parameters[task == .text ? "task" : port.id]?.string : nil
            if let input = context.inputs[port.id] {
                guard text?.isEmpty != false else { throw InferenceFailure.invalidRequest("Multiple text sources") }
                if port.kinds.contains(.text), case .data(.text(let literal)) = input {
                    try WorkflowDatum.text(literal).validate()
                    values[port.id] = [.text(literal)]
                    continue
                }
                if task == .video && (port.id == "firstFrame" || port.id == "lastFrame") {
                    let target = try frameDimensions(node)
                    let frame = try await host.videoFrame(input, port: port.id, node: node, width: target.width, height: target.height)
                    frames.append(frame)
                    values[port.id] = [.frame(frame.reference)]
                    continue
                }
                for ref in try port.resolveAssets(input) {
                    if ref.kind == .text {
                        let answer = try await host.readInputText(ref)
                        values[port.id, default: []].append(.text(answer))
                    } else if task == .pitch {
                        let input = try await host.pitchInput(ref, context: context)
                        values[port.id] = [.analysis(input)]
                    } else if ref.kind == .audio && ["sourceAudio", "referenceAudio"].contains(port.id) {
                        let (url, asset) = try await store.workflowMedia(ref)
                        guard let format = asset.metadata.audio?.format, let sampleRate = Int(exactly: format.sampleRate) else {
                            throw DIssue(code: "workflow.issue.missingAudioSpecification")
                        }
                        let source = AudioSourceReference(url: url, sha256: ref.sha256, frameCount: format.frameCount,
                                                        sampleRate: sampleRate, channels: format.channelCount)
                        try source.validate()
                        values[port.id, default: []].append(.audioSource(source))
                    } else if ref.kind == .notes || ref.kind == .chords {
                        let bytes = try await store.workflowData(ref)
                        guard let json = String(data: bytes, encoding: .utf8) else {
                            throw InferenceFailure.invalidRequest("Invalid score")
                        }
                        values[port.id, default: []].append(.text(json))
                    } else {
                        let (url, _) = try await store.workflowMedia(ref)
                        values[port.id, default: []].append(.file(url: url, sha256: ref.sha256))
                    }
                }
            } else if let text, !text.isEmpty { values[port.id] = [.text(text)] }
        }
        let invocation = try invocation(node, inputs: values, directory: directory)
        return try InferenceRequest.freeze(id: context.stepID, model: binding.reference,
                                input: .declared(invocation), priority: task == .text ? host.languagePriority : nil,
                                loadingSelection: loadingSelection(node))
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
            for row in grid.rows where !row.rest && !row.tie {
                guard row.lyric.count == 1, row.lyric.unicodeScalars.first?.properties.isIdeographic == true,
                      !row.reading.isEmpty, MelodyGrid.key(row.reading).utf8.allSatisfy({ (97...122).contains($0) }) else {
                    throw DIssue(code: "melody.reading")
                }
            }
            values["notes"] = [.text(raw)]
        }
        if ordered, let json = node.parameters["messagesJSON"]?.string,
           let messages = try WorkflowLanguageMessageForm.messages(json, images: [], videos: []) {
            values["messages"] = messages.map(EngineInputValue.message)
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
    var usesImageCandidates: Bool { modelKind == .image && outputs.contains { $0.kinds.contains(.images) } }
}

extension WorkflowExecutionContext {
    func checkPublicationOwner(_ owner: Self?) throws {
        let operations = [node.operationID, owner?.node.operationID].compactMap { $0 }
        guard operations.contains(where: { $0 == "d.text.rewrite" || DeclaredModel.route($0) != nil }) else { return }
        guard let owner, owner.node == node, owner.inputs == inputs, owner.address == address,
              owner.graphID == graphID else {
            throw DIssue("Different frozen call", code: "workflow.issue.noFrozenCallSave")
        }
    }
}
