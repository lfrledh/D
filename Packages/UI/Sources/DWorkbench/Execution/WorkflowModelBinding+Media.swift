import DInference
import Foundation

extension WorkflowModelBinding {
    /// Validate against the selected operation and the exact execution lease.
    /// An engine may register several backends with different runtime identifiers.
    func installedMedia(_ request: InferenceRequest, in session: WorkbenchSession,
                        operation: String, root: URL) throws -> InferenceRequest {
        guard reference.installationID != nil || installationID != nil else { return request }
        // Sessions using only injected, typed backends have no engine catalog.
        guard !session.mediaBindings.isEmpty else { return request }
        let rejected = InferenceFailure.inputIntegrityChanged("Changed media installation")
        let rows = ModelCatalog.publicInventory.filter { $0.workflowIdentity == identity && $0.workflowProfileID == operation }
        guard reference.installationID != nil, request.model == reference,
              operationID == operation, rows.count == 1, let spec = rows.first?.availableDeclaration,
              spec.executionRevision == reference.revision,
              let adapter = session.mediaBindings[spec.id], adapter.backendID == backendID else { throw rejected }
        let projected = try adapter.project(request)
        guard Self.preservesMediaInputs(request.input, in: projected),
              projected.modelID == spec.id, projected.task.capability == request.input.capability,
              projected.method == request.explicitLowMemoryMethod, projected.outputDirectory.standardizedFileURL.path == root.standardizedFileURL.path
        else { throw rejected }
        var fields = projected.parameters
        if let seed = projected.seed { fields["seed"] = .number(Decimal(seed)) }
        let call = try spec.invocation(for: projected.task, inputs: projected.inputs, parameters: fields,
                                      method: projected.method, outputDirectory: root.reservingOutput(for: request.id))
        guard call.inputs == projected.inputs, call.parameters == projected.parameters, call.seed == projected.seed else { throw rejected }
        return try InferenceRequest.freeze(id: request.id, model: reference, input: .declared(call),
            memoryBudgetBytes: request.memoryBudgetBytes, priority: request.priority, loadingSelection: request.loadingSelection)
    }

    // Checking a declaration against its own reconstruction alone cannot detect
    // a binding that silently rewrote the input before the declaration was made.
    private static func preservesMediaInputs(_ source: InferenceInput, in call: EngineInvocation) -> Bool {
        guard let prompts = call.inputs["prompt"], prompts.count == 1, case .text(let prompt) = prompts[0]
        else { return false }
        switch source {
        case .video(let video):
            return call.seed == video.seed && prompt.utf8.elementsEqual(video.prompt.utf8)
                && call.inputs["firstFrame"] == video.firstFrame.map { [.frame($0)] }
                && call.inputs["lastFrame"] == video.lastFrame.map { [.frame($0)] }
        case .audio(let audio):
            return call.seed == audio.seed && prompt.utf8.elementsEqual(audio.prompt.utf8)
                && call.inputs["sourceAudio"] == audio.source.map { [.audioSource($0)] }
        default: return false
        }
    }
}
