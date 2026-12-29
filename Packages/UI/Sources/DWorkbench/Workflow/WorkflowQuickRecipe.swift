import DInference
import Foundation

/// Recipe identity pins the user's selection and its executable installation separately.
/// No file paths, permissions or model bytes are copied into the graph.
struct QuickRecipeInstallation: Codable, Equatable, Sendable {
    let identity: String
    let selected: UUID
    let executable: UUID
    let revision: String

    static func execution(for request: InferenceRequest, in records: [InferenceExecutionRecord]) throws -> UUID {
        guard let original = request.model.installationID else { throw QuickRecipeFailure.incompleteParameters }
        let completed = records.filter { $0.requestID == request.id && $0.state == .completed }
        guard !completed.isEmpty else { return original }
        guard completed.count == 1, let record = completed.first, record.model == request.model else {
            throw QuickRecipeFailure.incompleteParameters
        }
        guard let execution = record.executionModel, execution != request.model else { return original }
        guard let id = execution.installationID, execution.revision == request.model.revision,
              record.executionStarted == true, record.preparationIdentity?.isEmpty == false,
              record.method == request.explicitLowMemoryMethod || record.executionModelIdentityToken?.isEmpty == false
        else { throw QuickRecipeFailure.incompleteParameters }
        // Explicit selection goes straight to preparation, without an automatic plan seal.
        if let fixed = request.explicitLowMemoryMethod {
            guard record.explicitlySelected, record.method == fixed else { throw QuickRecipeFailure.incompleteParameters }
        }
        return id
    }
}

/// Non-presentational failures. The caller owns its selection and recovery UI.
public enum QuickRecipeFailure: Error, Sendable, Equatable {
    case targetChanged, notCollected, sourceUnavailable, incompleteParameters
    case missingInput, installationChanged, unsupportedOutput
}

extension WorkflowController {
    /// Resolve the receipt in the destination, never the currently displayed draft.
    /// No graph mutation, model execution, installation change or file copy.
    public func collectedQuickWorkflow(for result: WorkflowAssetReference, from source: ProjectStore,
                                       target: WorkflowCanvasInsertionTarget,
                                       isCurrent stillSelected: @MainActor () -> Bool) async throws -> WorkflowGraph {
        let owner = services.store
        func checkTarget() throws {
            try Task.checkCancellation()
            guard stillSelected(), isCurrent(target), canResolveCollectedRecipe else {
                throw QuickRecipeFailure.targetChanged
            }
            guard isCollected(.asset(result)) else { throw QuickRecipeFailure.notCollected }
        }
        try checkTarget()
        let receipts = try await owner.quickCollectionReceipts()
        guard let receipt = receipts.first(where: {
            if case .saved(_, let ref, _) = $0 { return ref == result }
            return false
        }) else { throw QuickRecipeFailure.notCollected }
        let origin = receipt.target
        let manifest = await source.snapshot()
        guard origin.instanceID == target.instanceID, result.projectID == target.projectID,
              origin.sourceInstanceID == manifest.effectiveInstanceID, origin.source.projectID == manifest.id,
              let runID = origin.sourceRunID, try await source.matchesLocation(source.rootURL),
              let run = try await source.quickCreationState().runs.first(where: { $0.id == runID }) else {
            throw QuickRecipeFailure.sourceUnavailable
        }
        try checkTarget()
        let original = try await source.assetMetadataSnapshot(id: origin.source.assetID, reference: origin.source)
        let destination = try await owner.assetMetadataSnapshot(id: result.assetID, reference: result)
        guard let record = original.record, record.reference == origin.source,
              let published = destination.record, published.reference == result,
              record.operationID == run.draft.node.operationID,
              let request = record.request, request == published.request,
              published.parents.count == record.parents.count,
              let installation = run.installationID,
              let revision = request.model.revision, !revision.isEmpty,
              let identity = run.draft.node.parameters["modelID"]?.string, !identity.isEmpty,
              record.metadata["modelIdentity"] == identity,
              let kind = registry.operation(run.draft.node.operationID)?.definition.modelKind else {
            throw QuickRecipeFailure.incompleteParameters
        }
        var mapping: [WorkflowAssetReference: WorkflowAssetReference] = [:]
        for (old, new) in zip(record.parents, published.parents) {
            guard old.assetID == new.assetID, old.kind == new.kind, old.sha256 == new.sha256,
                  new.projectID == result.projectID else { throw QuickRecipeFailure.missingInput }
            mapping[old] = new
        }
        let effective = try QuickRecipeInstallation.execution(for: request, in: run.executionRecords ?? [])
        let pin = QuickRecipeInstallation(identity: identity, selected: installation,
                                          executable: effective, revision: revision)
        let graph = try recipeGraph(run, record: record, input: request.input, mapping: mapping,
                                    installation: pin, name: destination.asset.name)
        guard let model = graph.nodes.first(where: { $0.recipeInstallation != nil }) else {
            throw QuickRecipeFailure.incompleteParameters
        }
        try await services.verifyAsset(result)
        for ref in Set(mapping.values) { try await services.verifyAsset(ref) }
        try checkTarget()
        guard services.capturedInstallation(for: model)?.rawValue == installation else {
            throw QuickRecipeFailure.installationChanged
        }
        do {
            try await services.checkPlannedModel(model, kind: kind, hasReference: run.draft.inputs["ref"] != nil, original: request)
        } catch {
            try checkTarget()
            switch DIssue.presentation(for: error)?.code {
            case "workflow.issue.modelIdentityMismatch", "model.failure.modelRecordMissing",
                 "model.failure.resourceNotRegistered", "model.failure.knownResourceRevisionMismatch",
                 "state.failure.installationNodeModelIdentityMismatch", "state.failure.executionEngineInstallationVersionMismatch":
                throw QuickRecipeFailure.installationChanged
            default: throw error
            }
        }
        guard case .saved(_, let current, _)? = try await owner.quickCollectionReceipt(origin), current == result else {
            throw QuickRecipeFailure.notCollected
        }
        try checkTarget()
        guard services.capturedInstallation(for: model)?.rawValue == installation else {
            throw QuickRecipeFailure.installationChanged
        }
        return graph
    }

    /// Create a new editable graph in one Undo step. Save failure leaves the
    /// editable graph in memory: retry saveExplicitEdits(), never create it again.
    @discardableResult
    public func addCollectedQuickWorkflow(for result: WorkflowAssetReference, from source: ProjectStore,
                                         target: WorkflowCanvasInsertionTarget,
                                         isCurrent stillSelected: @MainActor () -> Bool) async throws -> UUID {
        let next = try await collectedQuickWorkflow(for: result, from: source, target: target, isCurrent: stillSelected)
        guard !Task.isCancelled, stillSelected(), isCurrent(target), isCollected(.asset(result)), canResolveCollectedRecipe else {
            throw QuickRecipeFailure.targetChanged
        }
        appendRecipeGraph(next)
        try await saveExplicitEdits()
        return next.id
    }

    func recipeGraph(_ run: QuickRunRecord, record: WorkflowAssetRecord, input: InferenceInput,
                     mapping: [WorkflowAssetReference: WorkflowAssetReference],
                     installation: QuickRecipeInstallation, name: String) throws -> WorkflowGraph {
        var model = run.draft.node
        guard let definition = registry.definition(for: model),
              let category = QuickCategory.category(for: model.operationID),
              definition.fields.allSatisfy({ model.parameters[$0.id] != nil }),
              run.status == .completed, run.languageEnd?.interrupted != true else {
            throw QuickRecipeFailure.incompleteParameters
        }
        try registry.validate(model)
        let p = model.parameters
        let route = DeclaredModel.route(model.operationID)
        let promptPort = route?.recipePromptPort ?? (category == .text ? "task" : "prompt")
        let promptField = category == .text ? "task" : (route == nil ? "promptText" : promptPort)
        let bad = QuickRecipeFailure.incompleteParameters
        guard let prompt = p[promptField]?.string, run.draft.inputs[promptPort] == nil,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw bad }
        let seed = p["seed"]?.string.flatMap(UInt64.init)
        let candidates = definition.usesImageCandidates
        if !candidates {
            guard record.stepID == run.id, run.outputs.values.contains(where: { $0.asset == record.reference }) else { throw bad }
        }
        let output: WorkflowDataKind
        switch (category, input) {
        case _ where route != nil:
            guard let route, case .declared(let call) = input,
                  record.request?.loadingSelection == route.loadingSelection(model), let key = route.recipePromptPort, key == promptPort,
                  run.outputs["output"]?.asset == record.reference,
                  call.matchesMediaOperation(model.operationID, revision: installation.revision),
                  route.identity == installation.identity, route.task == call.task,
                  route.output == record.reference.kind else { throw bad }
            try route.checkStoredInputs(call, draft: run.draft, asset: record, prompt: prompt)
            // A connected prompt and a literal must never be submitted together.
            model.parameters[promptField] = .text("")
            output = route.output
        case (.image, _) where input.capability == .imageGeneration:
            guard let image = try input.frozenImage() else { throw bad }
            guard let item = run.candidates.first(where: { $0.asset == record.reference }),
                  item.attemptID == record.stepID, item.error == nil, UInt64(item.seed) == image.seed,
                  prompt == image.prompt, seed == image.seed, p["randomSeed"]?.flag != true,
                  p["width"]?.integer == image.width, p["height"]?.integer == image.height,
                  p["steps"]?.integer == image.steps, p["count"]?.integer == 1,
                  p["guidance"]?.decimal.map({ Float($0) }) == image.guidanceScale else { throw bad }
            let refs = run.draft.inputs["ref"]?.datum?.assetReferences ?? []
            guard try image.resolvedReferences().count == refs.count,
                  refs == record.parents else { throw QuickRecipeFailure.missingInput }
            output = .list
        case (.video, .declared(let call)) where call.task == .video:
            guard call.matchesMediaOperation(model.operationID, revision: installation.revision),
                  prompt == call.prompt, seed == call.seed, p["width"]?.integer == (try call.positive("width")),
                  p["height"]?.integer == (try call.positive("height")), p["steps"]?.integer == (try call.positive("steps")),
                  p["frameCount"]?.integer == (try call.positive("frameCount")) else { throw bad }
            output = .video
        case (.video, .video(let video)):
            guard prompt == video.prompt, seed == video.seed, p["width"]?.integer == video.width,
                  p["height"]?.integer == video.height, p["steps"]?.integer == video.steps,
                  p["frameCount"]?.integer == video.frameCount else { throw bad }
            output = .video
        case (.audio, .declared(let call)) where call.task == .music && call.parameters["durationFrames"] != nil:
            let audio = try call.noteArguments()
            guard prompt == audio.prompt, seed == audio.seed,
                  p["durationFrames"]?.integer == audio.noteSequence?.durationFrames else { throw bad }
            if run.draft.inputs["notes"] == nil && run.draft.inputs["chords"] == nil,
               audio.noteSequence?.notes != nil { throw QuickRecipeFailure.missingInput }
            output = .audio
        case (.audio, .declared(let call)) where call.task == .music:
            guard call.matchesMediaOperation(model.operationID, revision: installation.revision),
                  prompt == call.prompt, seed == call.seed else { throw bad }
            output = .audio
        case (.audio, .audio(let audio)):
            guard prompt == audio.prompt, seed == audio.seed else { throw bad }
            output = .audio
        case (.text, .text(let text)):
            // Only the final text port is connected. Never expose raw reasoning
            // or insert structured output into a text-only preview.
            guard (p["messagesJSON"]?.string ?? "").isEmpty,
                  run.outputs["output"]?.kind == .text,
                  text.seed == seed else { throw QuickRecipeFailure.unsupportedOutput }
            output = .text
        default: throw QuickRecipeFailure.unsupportedOutput
        }
        model.id = UUID()
        model.recipeInstallation = installation
        func make(_ id: String) throws -> WorkflowNode {
            guard let op = registry.operation(id) else { throw QuickRecipeFailure.unsupportedOutput }
            var node = op.definition.makeNode { key, fallback in creationText(key, fallback) }
            node.title = creationText("workflow.operation." + id + ".title", op.definition.title)
            return node
        }
        var text = try make("d.text.input")
        text.parameters["text"] = .text(prompt)
        var graph = WorkflowGraph(name: name, nodes: [text, model],
            connections: [.init(sourceNode: text.id, targetNode: model.id, targetPort: promptPort)],
            layout: [.init(nodeID: text.id, x: 0, y: 0), .init(nodeID: model.id, x: 280, y: 0)])
        // Inputs referenced by the result must already be in the destination.
        // Never copy, drop or silently reorder conditions to build a recipe.
        func mapped(_ value: WorkflowDatum) throws -> WorkflowDatum {
            switch value {
            case .asset(let ref):
                guard let dest = mapping[ref] else { throw QuickRecipeFailure.missingInput }
                return .asset(dest)
            case .list(let type, let items):
                return .list(element: type, items: try items.map { .init(id: $0.id, value: try mapped($0.value)) })
            default:
                guard value.assetReferences.isEmpty else { throw QuickRecipeFailure.missingInput }
                return value
            }
        }
        for (index, entry) in run.draft.inputs.sorted(by: { $0.key < $1.key }).enumerated() {
            guard let datum = entry.value.datum else { throw QuickRecipeFailure.missingInput }
            var node = try make("d.value.input")
            node.dataConfiguration = .init(value: try mapped(datum))
            graph.nodes.append(node)
            graph.layout.append(.init(nodeID: node.id, x: 0, y: 300 * Double(index + 1)))
            graph.connections.append(.init(sourceNode: node.id, targetNode: model.id, targetPort: entry.key))
        }
        var tail = model.id
        if candidates {
            let list = try make("d.value.candidates")
            graph.nodes.append(list)
            graph.connections.append(.init(sourceNode: model.id, targetNode: list.id))
            graph.layout.append(.init(nodeID: list.id, x: 560, y: 0))
            tail = list.id
        }
        var preview = try make(WorkflowAssetContainer.previewID)
        preview.parameters["kind"] = .text(output.rawValue)
        graph.nodes.append(preview)
        graph.layout.append(.init(nodeID: preview.id, x: candidates ? 870 : 620, y: 0, width: 300))
        graph.connections.append(.init(sourceNode: tail, sourcePort: candidates ? "successful" : "output",
                                       targetNode: preview.id))
        try registry.validate(graph)
        _ = try WorkflowPlanCompiler(registry: registry).compile(graph)
        return graph
    }
}

private extension DeclaredModel {
    var recipePromptPort: String? {
        if schema.inputs["prompt"] != nil { return "prompt" }
        if schema.inputs["text"] != nil { return "text" }
        return nil
    }

    /// Reconstruct the request using the original port identities. Reuse the
    /// recorded transformed frame only for comparison, never for the new graph.
    func checkStoredInputs(_ call: EngineInvocation, draft: QuickDraft,
                           asset: WorkflowAssetRecord, prompt: String) throws {
        let bad = QuickRecipeFailure.incompleteParameters
        guard let key = recipePromptPort, call.inputs[key] == [.text(prompt)] else { throw bad }
        let node = draft.node
        guard (node.parameters["messagesJSON"]?.string ?? "").isEmpty else {
            throw QuickRecipeFailure.unsupportedOutput
        }
        var values: [String: [EngineInputValue]] = [key: [.text(prompt)]]
        for port in ["lyrics", "text"] where port != key && schema.inputs[port] != nil {
            if let value = node.parameters[port]?.string, !value.isEmpty { values[port] = [.text(value)] }
        }
        var sources: [WorkflowAssetReference] = []
        for (port, input) in draft.inputs {
            guard values[port] == nil, let datum = input.datum else { throw bad }
            if case .text(let text) = datum { values[port] = [.text(text)]; continue }
            let refs = datum.assetReferences
            guard !refs.isEmpty, let frozen = call.inputs[port], frozen.count == refs.count else {
                throw QuickRecipeFailure.missingInput
            }
            for (ref, item) in zip(refs, frozen) {
                switch item {
                case .frame(let normalized):
                    guard asset.metadata[port + ".originalSHA256"] == ref.sha256,
                          asset.metadata[port + ".originalAssetID"] == ref.assetID.uuidString,
                          asset.metadata[port + ".originalVersion"] == ref.version.uuidString,
                          asset.metadata[port + ".normalizedSHA256"] == normalized.contentSHA256 else { throw bad }
                case .file(_, let hash): guard hash == ref.sha256 else { throw bad }
                case .audioSource(let source): guard source.sha256 == ref.sha256 else { throw bad }
                default: throw QuickRecipeFailure.unsupportedOutput
                }
                sources.append(ref)
            }
            values[port] = frozen
        }
        guard sources.count == asset.parents.count, Set(sources) == Set(asset.parents),
              let rebuilt = try? invocation(node, inputs: values, directory: call.outputDirectory), rebuilt == call else { throw bad }
    }
}
