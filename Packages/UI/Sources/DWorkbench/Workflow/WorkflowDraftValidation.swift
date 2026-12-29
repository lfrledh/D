import Foundation
import DInference

/// The operation describes the fields that its compact form can edit.
/// Display style is independent of the model and is never persisted.
public enum QuickAudioPresentation: Sendable, Equatable {
    case timedPrompt, vocalTrack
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
