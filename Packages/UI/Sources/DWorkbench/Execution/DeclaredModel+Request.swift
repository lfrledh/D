import DInference
import Foundation

extension DeclaredModel {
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
                 frames: inout [WorkflowServices.PreparedVideoFrame],
                 photos: inout [PreparedVisualInput]) async throws -> InferenceRequest {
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
                    } else if task == .text, port.id == "images", ref.kind == .image {
                        let photo = try await host.preparedLanguageImage(ref)
                        photos.append(photo)
                        try host.checkCancellation()
                        values[port.id, default: []].append(.image(photo.reference))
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
}
