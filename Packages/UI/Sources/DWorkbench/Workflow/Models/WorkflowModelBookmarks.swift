import Foundation

/// Private application preferences, never graph data or exported provenance.
/// ModelLibrary remains the installation owner; this retains existing
/// user-granted text/legacy image bookmarks without making another installer.
@MainActor struct WorkflowModelBookmarks {
    struct Entry: Codable, Equatable {
        let identity: String
        let kind: WorkflowModelKind
        let name: String
        let bookmark: Data
    }
    private struct Archive: Codable { var version = 1; var entries: [Entry] = [] }
    let settings: UserDefaults
    static let key = "workbench.workflowModelBookmarks.v1"
    func entries() throws -> [Entry] {
        guard let object = settings.object(forKey: Self.key) else { return [] }
        guard let data = object as? Data, data.count <= 4 * 1024 * 1024,
              let value = try? JSONDecoder().decode(Archive.self, from: data), value.version == 1,
              value.entries.count <= 128, Set(value.entries.map(\.identity)).count == value.entries.count,
              value.entries.allSatisfy({ !$0.identity.isEmpty && !$0.bookmark.isEmpty }) else {
            throw DIssue(code: "workflow.issue.modelAuthorizationDamaged")
        }
        return value.entries
    }
    private static let installationKey = "workbench.workflowImageInstallations.v1"
    private func installations() throws -> [String: String] {
        guard let object = settings.object(forKey: Self.installationKey) else { return [:] }
        guard let table = object as? [String: String], table.count <= 128,
              table.allSatisfy({ !$0.key.isEmpty && UUID(uuidString: $0.value) != nil }) else {
            throw DIssue(code: "workflow.issue.imageBindingDamaged")
        }
        return table
    }
    func installationIdentities() throws -> [String] { try installations().keys.sorted() }
    func imageIdentities() throws -> [String] { try installationIdentities().filter { $0.hasPrefix("image:") } }
    func installation(for identity: String) throws -> ModelID? {
        try installations()[identity].flatMap { UUID(uuidString: $0) }.map { ModelID(rawValue: $0) }
    }
    enum Source: Equatable {
        case selected(ModelID)
        case directory(Entry)
        case unique(ModelID)
    }
    func selectedSource(identity: String, kind: WorkflowModelKind) throws -> Source? {
        if let id = try installation(for: identity) { return .selected(id) }
        if let entry = try entries().first(where: { $0.identity == identity && $0.kind == kind }) {
            return .directory(entry)
        }
        return nil
    }

    func source(identity: String, kind: WorkflowModelKind,
                inventory: () async throws -> [ModelID]) async throws -> Source {
        if let saved = try selectedSource(identity: identity, kind: kind) { return saved }
        // The UI projection can still be empty on cold open or in a temporary chat.
        let available = try await inventory()
        try Task.checkCancellation()
        guard try selectedSource(identity: identity, kind: kind) == nil else {
            throw DIssue(code: "workflow.issue.modelIdentityMismatch")
        }
        guard available.count <= 1 else { throw DIssue(code: "modelManagement.multipleFiles") }
        guard let id = available.first else { throw DIssue(code: "state.failure.installedModelRequiredForNode") }
        return .unique(id)
    }

    func rememberInstallation(identity: String, id: ModelID) throws {
        var table = try installations(); table[identity] = id.description
        guard table.count <= 128 else { throw DIssue(code: "workflow.issue.modelRecordCountLimit") }
        settings.set(table, forKey: Self.installationKey)
    }
    func remember(identity: String, kind: WorkflowModelKind, name: String, bookmark: Data) throws {
        guard !identity.isEmpty, !bookmark.isEmpty else { throw DIssue(code: "workflow.issue.modelAuthorizationEmpty") }
        var values = try entries()
        values.removeAll { $0.identity == identity }
        values.append(.init(identity: identity, kind: kind, name: name, bookmark: bookmark))
        guard values.count <= 128 else { throw DIssue(code: "workflow.issue.modelRecordLimitPreserve") }
        let encoded = try JSONEncoder().encode(Archive(entries: values))
        guard encoded.count <= 4 * 1024 * 1024 else { throw DIssue(code: "workflow.issue.modelAuthorizationLimit") }
        var bound = try installations(); bound.removeValue(forKey: identity)
        settings.set(encoded, forKey: Self.key)
        settings.set(bound, forKey: Self.installationKey)
    }
}

/// Captured before an asynchronous chooser. Selection changes do not redirect it.
public struct WorkflowModelSelectionTarget: Sendable, Equatable {
    public let graphID: UUID
    public let nodeID: UUID
    public let operationID: String
    public let kind: WorkflowModelKind
    public let previousIdentity: String
    let scope: WorkflowCanvasInsertionTarget?
    let editToken: UUID?
    public let canFollowDefault: Bool
    public var canChangeModel: Bool { previousIdentity.isEmpty || canFollowDefault }

    init(graphID: UUID, nodeID: UUID, operationID: String, kind: WorkflowModelKind,
         previousIdentity: String, scope: WorkflowCanvasInsertionTarget? = nil,
         editToken: UUID? = nil, canFollowDefault: Bool = false) {
        self.graphID = graphID
        self.nodeID = nodeID
        self.operationID = operationID
        self.kind = kind
        self.previousIdentity = previousIdentity
        self.scope = scope
        self.editToken = editToken
        self.canFollowDefault = canFollowDefault
    }

    /// Check before remembering an installation, not only before editing the graph.
    public func validateSelection(_ identity: String) throws {
        guard identity.hasPrefix(kind.rawValue + ":"), identity.utf8.count > kind.rawValue.utf8.count + 1,
              identity.utf8.count <= 4096, !identity.contains("\0"),
              WorkflowModelRoutes.permitsSelection(operationID: operationID, modelID: identity) else {
            throw DIssue("Model does not match operation.", code: "workflow.node.prepare.identityMismatch")
        }
        guard canChangeModel || previousIdentity == identity else {
            throw DIssue("A fixed model node cannot change model identity.", code: "workflow.model.fixedIdentity")
        }
    }
}
