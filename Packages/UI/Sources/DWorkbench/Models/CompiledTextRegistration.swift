import DInference
import Foundation

/// A declaration is descriptive, not executable. Only the app can supply the
/// implementation. Historical identities remain resolvable after withdrawal.
public struct CompiledTextRegistration: Equatable, Sendable {
    public let id, repository, revision, title, backendID, version, operation, device, precision: String
    public let offered: Bool
    public let maximumPromptTokens, maximumOutputTokens, contextTokens, defaultInput, defaultOutput: Int
    public let temperature, topP: Double
    public let orderedMessages, rewrite, layered: Bool

    public static func operation(_ id: String) -> Self? {
        all.first { $0.operation == id }
    }

    public static func identity(_ modelID: String) -> Self? {
        all.first { "text:" + $0.revision == modelID }
    }

    public func matches(_ entry: ModelCatalogEntry) -> Bool {
        entry.id == id && entry.repository == repository && entry.revision == revision &&
        entry.title == title && entry.workflowIdentity == "text:" + revision &&
        entry.workflowProfileID == operation && entry.imageProfile == nil &&
        entry.preparation == .none && !entry.localPreparedOnly && !entry.files.isEmpty
    }

    public var capability: TextExecutionCapability {
        let policy = TextModulePolicy(operation: operation, contextTokens: contextTokens,
                                      orderedMessages: orderedMessages, layered: layered)
        return TextExecutionCapability(maximumPromptTokens: maximumPromptTokens,
                                       maximumOutputTokens: maximumOutputTokens,
                                       profile: policy.profile, module: policy)
    }

    func accepts(_ adapter: WorkflowModelAdapter) -> Bool {
        offered && adapter.kind == .text && adapter.modelRevision == revision &&
        adapter.operationID == operation && adapter.backendID == backendID &&
        adapter.textCapability == capability && adapter.imageRecipe == nil
    }
}
