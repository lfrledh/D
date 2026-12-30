import Foundation
import DInference

/// The operation describes the fields that its compact form can edit.
/// Display style is independent of the model and is never persisted.
public enum QuickAudioPresentation: Sendable, Equatable {
    case timedPrompt, vocalTrack
}

/// Input guidance only for operations that require this particular local field.
/// A connection or ordered message list supplies the input independently.
public enum WorkflowPromptCheck {
    /// A model's input port and its editable field can have different IDs.
    /// Linked text and a frozen list of messages remain distinct input sources.
    private static func input(_ definition: WorkflowOperationDefinition) -> (port: String, field: String)? {
        if let model = DeclaredModel.route(definition.id) {
            if model.task == .text, model.schema.inputs["prompt"] != nil {
                return ("prompt", "task")
            }
            for key in ["prompt", "text"] where model.schema.inputs[key]?.required == true {
                return (key, key)
            }
            return nil
        }
        switch definition.quickCategory {
        case .text: return ("task", "task")
        case .image, .video: return ("prompt", "promptText")
        case .audio where definition.quickAudio == .timedPrompt: return ("prompt", "promptText")
        default: return nil
        }
    }

    public static func fieldID(for definition: WorkflowOperationDefinition) -> String? {
        input(definition)?.field
    }

    public static func issue(for node: WorkflowNode, definition: WorkflowOperationDefinition,
                             connected: Set<String>) -> DIssue? {
        guard let (port, field) = input(definition) else { return nil }
        if field == "task", !(node.parameters["messagesJSON"]?.string ?? "").isEmpty {
            // A frozen message list can refer to linked media but cannot be combined
            // with a second prompt. Historical forms keep their original precedence.
            if DeclaredModel.route(definition.id)?.ordered == true,
               connected.contains(port) || !(node.parameters[field]?.string ?? "").isEmpty {
                return DIssue(nodeID: node.id, port: port, code: "workflow.validation.multipleInputSources")
            }
            return nil
        }
        if DeclaredFieldRules.hides(field, on: node) { return nil }
        if connected.contains(port), DeclaredModel.route(definition.id) != nil,
           let value = node.parameters[field]?.string, !value.isEmpty {
            return DIssue(nodeID: node.id, port: port, code: "workflow.validation.multipleInputSources")
        }
        guard !connected.contains(port), definition.fields.contains(where: { $0.id == field }),
              let text = node.parameters[field]?.string, !text.contains("\0") else { return nil }
        if definition.quickAudio == .timedPrompt && text.utf8.count > 4096 {
            return DIssue(nodeID: node.id, port: port, code: "workflow.input.descriptionTooLong")
        }
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return DIssue(nodeID: node.id, port: port, code: definition.quickAudio == .timedPrompt
            ? "workflow.input.musicRequired" : "workflow.input.promptRequired")
    }
}

/// Both editors apply the same field and port checks. The compact editor
/// alone can reject settings that require the full canvas.
@MainActor
enum WorkflowDraftValidation {
    static func issue(_ draft: QuickDraft, extra: () -> DIssue? = { nil }) -> DIssue? {
        guard let definition = WorkflowRegistry.standard.definition(for: draft.node) else { return DIssue("Unknown operation", code: "quick.failure.unknownOperation") }
        if let model = draft.node.parameters["modelID"]?.string,
           !WorkflowModelRoutes.permitsSelection(operationID: draft.node.operationID, modelID: model) {
            return DIssue("This model is unavailable.", code: "model.availability.notInThisVersion")
        }
        if let issue = extra() { return issue }
        if let issue = WorkflowPromptCheck.issue(for: draft.node, definition: definition,
                                                 connected: Set(draft.inputs.keys)) { return issue }
        guard (1...8).contains(draft.attempts) else { return DIssue(code: "quick.failure.independentAttemptCountLimit") }
        for field in definition.fields {
            guard let raw = draft.fieldText[field.id], !DeclaredFieldRules.hides(field.id, on: draft.node) else { continue }
            switch field.kind {
            case .integer: if Int(raw) == nil { return DIssue(field.title + "需要整数", code: "quick.failure.fieldNeedsInteger", arguments: ["field": field.id]) }
            case .decimal: if Double(raw)?.isFinite != true { return DIssue(field.title + "需要有效数值", code: "quick.failure.fieldNeedsNumber", arguments: ["field": field.id]) }
            default: break
            }
        }
        for port in definition.inputs where port.assetListKind != nil {
            guard let value = draft.inputs[port.id] else { continue }
            do { _ = try Self.assetItems(from: value, port: port) }
            catch { return DIssue(port.title + "：" + error.localizedDescription, code: "quick.failure.portInput", arguments: DIssue.causeArguments(for: error).merging(["port": port.id]) { _, value in value }) }
        }
        do { try WorkflowRegistry.standard.validateInputs(draft.inputs, node: draft.node, connectedPorts: []) }
        catch { return DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed") }
        return nil
    }

    static func assetItems(from value: WorkflowValue?, port: WorkflowPortDefinition) throws -> [WorkflowDataItem] {
        guard let value else { return [] }
        do { _ = try port.resolveAssets(value) }
        catch {
            if case .data(.list(let element, let items)) = value {
                if items.isEmpty { throw DIssue(port: port.id, code: "quick.failure.orderedAssetListEmpty") }
                if Set(items.map(\.id)).count != items.count {
                    throw DIssue(port: port.id, code: "quick.failure.orderedAssetListDuplicateIdentity")
                }
                if let kind = port.assetListKind, element != .asset(kind) {
                    throw DIssue(port: port.id, code: "quick.failure.orderedAssetListPortTypeMismatch")
                }
            } else if case .data = value {
                throw DIssue(port: port.id, code: "quick.failure.savedInputAssetStructureInvalid")
            }
            throw error
        }
        if case .data(.list(_, let items)) = value { return items }
        guard let asset = value.asset else { throw DIssue(port: port.id, code: "quick.failure.inputNotAssetList") }
        return [WorkflowDataItem(id: asset.version.uuidString, value: .asset(asset))]
    }
}
