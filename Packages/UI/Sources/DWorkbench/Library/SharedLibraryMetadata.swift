import Foundation
import Observation

/// Presentation metadata only. Callers supply stable keys and actual capabilities/readiness.
public enum SharedLibraryItemKind: String, Codable, Sendable, CaseIterable {
    case model, component, program, tool, asset
}

public enum SharedLibraryReadiness: String, Codable, Sendable, CaseIterable {
    case available, unprepared, unavailable, unsupported, unknown
}

public enum SharedLibraryCompatibility: String, Codable, Sendable, CaseIterable {
    case compatible, incompatible, unknown

    public init(_ value: Bool?) {
        switch value {
        case true: self = .compatible
        case false: self = .incompatible
        case nil: self = .unknown
        }
    }
}

public struct SharedLibraryItem: Sendable, Equatable, Identifiable {
    /// The caller owns identity. Asset keys must include their project UUID; node-instance keys
    /// must be distinct from model keys. This service never interprets a key as a path.
    public let key: String
    public var id: String { key }
    public let title: String
    public let detail: String
    public let kind: SharedLibraryItemKind
    public let role: String
    public let inputs: Set<WorkflowDataKind>
    public let outputs: Set<WorkflowDataKind>
    public let contentKind: WorkflowDataKind?
    public let readiness: SharedLibraryReadiness
    public let compatible: Bool?
    public let assetFacts: SharedLibraryAssetFacts?
    public let facts: SharedLibraryFactConditions

    public init(key: String, title: String, detail: String = "", kind: SharedLibraryItemKind,
                role: String = "", inputs: Set<WorkflowDataKind> = [],
                outputs: Set<WorkflowDataKind> = [], contentKind: WorkflowDataKind? = nil,
                readiness: SharedLibraryReadiness = .unknown, compatible: Bool? = nil, assetFacts: SharedLibraryAssetFacts? = nil, facts: SharedLibraryFactConditions = .init()) {
        self.key = key; self.title = title; self.detail = detail; self.kind = kind
        self.role = role; self.inputs = inputs; self.outputs = outputs
        self.contentKind = contentKind; self.readiness = readiness; self.compatible = compatible; self.assetFacts = assetFacts; self.facts = facts
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key.utf8.elementsEqual(rhs.key.utf8)
            && lhs.title.utf8.elementsEqual(rhs.title.utf8)
            && lhs.detail.utf8.elementsEqual(rhs.detail.utf8)
            && lhs.role.utf8.elementsEqual(rhs.role.utf8)
            && lhs.kind == rhs.kind && lhs.inputs == rhs.inputs && lhs.outputs == rhs.outputs
            && lhs.contentKind == rhs.contentKind && lhs.readiness == rhs.readiness
            && lhs.compatible == rhs.compatible && lhs.assetFacts == rhs.assetFacts && lhs.facts == rhs.facts
    }
}

public enum SharedLibrarySearchCombination: String, Codable, Sendable { case all, any }

public struct SharedLibraryQuery: Codable, Sendable, Equatable {
    public var text: String
    /// Absent in old saved searches: retain intersection semantics.
    public var textTagCombination: SharedLibrarySearchCombination?
    public var kinds: Set<SharedLibraryItemKind>
    public var roles: Set<String>
    public var inputs: Set<WorkflowDataKind>
    public var outputs: Set<WorkflowDataKind>
    public var contentKinds: Set<WorkflowDataKind>
    public var readiness: Set<SharedLibraryReadiness>
    public var compatibility: Set<SharedLibraryCompatibility>
    public var allTagIDs: Set<UUID>
    public var anyTagIDs: Set<UUID>
    public var scope: SharedLibraryQueryScope?
    public var properties: SharedLibraryPropertyQuery?
    public var facts: SharedLibraryFactConditions?

    public init(text: String = "", kinds: Set<SharedLibraryItemKind> = [], roles: Set<String> = [],
                inputs: Set<WorkflowDataKind> = [], outputs: Set<WorkflowDataKind> = [],
                contentKinds: Set<WorkflowDataKind> = [], readiness: Set<SharedLibraryReadiness> = [],
                compatibility: Set<SharedLibraryCompatibility> = [], allTagIDs: Set<UUID> = [],
                anyTagIDs: Set<UUID> = [], scope: SharedLibraryQueryScope? = nil, properties: SharedLibraryPropertyQuery? = nil, textTagCombination: SharedLibrarySearchCombination? = nil, facts: SharedLibraryFactConditions? = nil) {
        self.text = text; self.kinds = kinds; self.roles = roles; self.inputs = inputs
        self.outputs = outputs; self.contentKinds = contentKinds; self.readiness = readiness
        self.compatibility = compatibility; self.allTagIDs = allTagIDs; self.anyTagIDs = anyTagIDs
        self.scope = scope; self.properties = properties; self.textTagCombination = textTagCombination; self.facts = facts
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
            && Set(lhs.roles.map { Data($0.utf8) }) == Set(rhs.roles.map { Data($0.utf8) })
            && lhs.kinds == rhs.kinds && lhs.inputs == rhs.inputs && lhs.outputs == rhs.outputs
            && lhs.contentKinds == rhs.contentKinds && lhs.readiness == rhs.readiness
            && lhs.compatibility == rhs.compatibility && lhs.allTagIDs == rhs.allTagIDs
            && lhs.anyTagIDs == rhs.anyTagIDs && lhs.scope == rhs.scope && lhs.properties == rhs.properties
            && lhs.textTagCombination == rhs.textTagCombination && lhs.facts == rhs.facts
    }
}

public struct SharedLibraryTag: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public init(id: UUID = UUID(), name: String) { self.id = id; self.name = name }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name.utf8.elementsEqual(rhs.name.utf8)
    }
}

public struct SharedLibraryFolder: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var parentID: UUID?
    public var memberKeys: Set<String>
    public init(id: UUID = UUID(), name: String, parentID: UUID? = nil, memberKeys: Set<String> = []) {
        self.id = id; self.name = name; self.parentID = parentID; self.memberKeys = memberKeys
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name.utf8.elementsEqual(rhs.name.utf8)
            && lhs.parentID == rhs.parentID && lhs.memberKeys == rhs.memberKeys
    }
}

public struct SharedLibrarySavedQuery: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var query: SharedLibraryQuery
    public init(id: UUID = UUID(), name: String, query: SharedLibraryQuery) {
        self.id = id; self.name = name; self.query = query
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.query == rhs.query
    }
}

public struct SharedLibraryMetadata: Codable, Sendable, Equatable {
    public var tags: [UUID: SharedLibraryTag] = [:]
    public var folders: [UUID: SharedLibraryFolder] = [:]
    public var savedQueries: [UUID: SharedLibrarySavedQuery] = [:]
    public var tagAssignments: [String: Set<UUID>] = [:]
    public var importedLegacyKeys: Set<String> = []
    public var runtimeAnnotations: [String: WorkflowValueAnnotation] = [:]
    public init() {}
    private enum CodingKeys: String, CodingKey { case tags, folders, savedQueries, tagAssignments, importedLegacyKeys, runtimeAnnotations }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tags = try c.decode([UUID: SharedLibraryTag].self, forKey: .tags)
        folders = try c.decode([UUID: SharedLibraryFolder].self, forKey: .folders)
        savedQueries = try c.decode([UUID: SharedLibrarySavedQuery].self, forKey: .savedQueries)
        tagAssignments = try c.decode([String: Set<UUID>].self, forKey: .tagAssignments)
        importedLegacyKeys = try c.decode(Set<String>.self, forKey: .importedLegacyKeys)
        runtimeAnnotations = try c.decodeIfPresent([String: WorkflowValueAnnotation].self, forKey: .runtimeAnnotations) ?? [:]
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tags == rhs.tags && lhs.folders == rhs.folders
            && lhs.savedQueries == rhs.savedQueries && lhs.tagAssignments == rhs.tagAssignments
            && lhs.importedLegacyKeys == rhs.importedLegacyKeys && lhs.runtimeAnnotations == rhs.runtimeAnnotations
    }
}

/// A tag draft is bound to logical objects, not the current selection or a list index.
public struct SharedLibraryTagEditBaseline: Sendable {
    public let assignments: [String: Set<UUID>]
    public let integratedKeys: Set<String>
    public let tags: [UUID: SharedLibraryTag]
    public init(keys: Set<String>, metadata: SharedLibraryMetadata) {
        assignments = Dictionary(uniqueKeysWithValues: keys.map { ($0, metadata.tagAssignments[$0] ?? []) })
        integratedKeys = metadata.importedLegacyKeys.intersection(keys)
        tags = metadata.tags
    }
}

public enum SharedLibraryError: Error, LocalizedError, Equatable {
    case invalidName, duplicateName(String), missingTag, missingFolder, missingQuery
    case invalidKey, invalidReference, folderCycle, folderDepth, invalidMembership, tagInSavedQuery
    case limitExceeded(String, presentationCode: String? = nil, arguments: [String: String]? = nil)
    case unsupportedSchema(Int)
    case corruptedMetadata(String, presentationCode: String? = nil, arguments: [String: String]? = nil)
    case invalidFileURL, externalChange, staleTagEdit, staleAnnotation, invalidProperty

    public var presentation: WorkflowIssue {
    let code: String
    var arguments: [String: String] = [:]
    switch self {
    case .invalidName: code = "invalidName"
    case .duplicateName(let name): code = "duplicateName"; arguments["name"] = name
    case .missingTag: code = "missingTag"
    case .missingFolder: code = "missingFolder"
    case .missingQuery: code = "missingQuery"
    case .invalidKey: code = "invalidKey"
    case .invalidReference: code = "invalidReference"
    case .folderCycle: code = "folderCycle"
    case .folderDepth: code = "folderDepth"
    case .invalidMembership: code = "invalidMembership"
    case .tagInSavedQuery: code = "tagInSavedQuery"
    case .limitExceeded(_, let key, let values):
        return WorkflowIssue(localizedDescription, code: key ?? "metadata.error.limitExceededUnknown", arguments: values ?? [:])
    case .unsupportedSchema(let version): code = "unsupportedSchema"; arguments["version"] = String(version)
    case .corruptedMetadata(_, let key, let values):
        return WorkflowIssue(localizedDescription, code: key ?? "metadata.error.corruptedUnknown", arguments: values ?? [:])
    case .invalidFileURL: code = "invalidFileURL"
    case .externalChange: code = "externalChange"
    case .staleTagEdit: code = "staleTagEdit"
    case .staleAnnotation: code = "staleAnnotation"
    case .invalidProperty: code = "invalidProperty"
    }
        return WorkflowIssue(localizedDescription, code: "metadata.error." + code, arguments: arguments)
    }

    public var errorDescription: String? {
        switch self {
        case .invalidName: "Name is empty or exceeds its length limit."
        case .duplicateName(let name): "Name already exists: \(name)"
        case .missingTag: "Tag no longer exists."
        case .missingFolder: "Folder no longer exists."
        case .missingQuery: "Saved query no longer exists."
        case .invalidKey: "Entry key is empty or too long."
        case .invalidReference: "Metadata refers to a missing tag or folder."
        case .folderCycle: "Folder ancestry contains a cycle."
        case .folderDepth: "Folders can be at most four levels deep."
        case .invalidMembership: "Only manual folders accept members."
        case .tagInSavedQuery: "Edit saved queries that reference this tag before deleting it."
        case .limitExceeded(let detail, _, _): "Metadata limit exceeded: \(detail)"
        case .unsupportedSchema(let version): "Unsupported library metadata schema \(version). Restore or upgrade the file before editing."
        case .corruptedMetadata(let detail, _, _): "Library metadata needs recovery: \(detail)"
        case .invalidProperty: "Invalid typed query or scope. Missing values are not zero."
        case .invalidFileURL: "Library metadata requires a local file URL."
        case .externalChange: "Library metadata changed on disk. Reopen or recover before editing."
        case .staleAnnotation: "This result information changed while editing. Your draft is retained; reopen to compare the current values."
        case .staleTagEdit: "These tags changed while editing. Your draft is retained; reopen to compare the current values."
        }
    }
}

private struct SharedLibraryEnvelope: Codable {
    var schema: Int
    var metadata: SharedLibraryMetadata
}

private struct SharedLibraryHeader: Decodable { let schema: Int }

@MainActor @Observable
public final class SharedLibraryStore {
    public private(set) var metadata: SharedLibraryMetadata
    @ObservationIgnored private let fileURL: URL?
    /// Exact bytes read at open or written by this instance; nil means the file was absent.
    @ObservationIgnored private var diskBaseline: Data?
    @ObservationIgnored private var diskSchema = 3
    public static func schemaTwoBackupURL(for url: URL) -> URL { url.appendingPathExtension("schema2-backup") }
    public static func schemaOneBackupURL(for url: URL) -> URL { url.appendingPathExtension("schema1-backup") }
    private var undoStack: [SharedLibraryMetadata] = []
    private var redoStack: [SharedLibraryMetadata] = []
    /// Retains at most 50 metadata snapshots, independent of the number of models or assets.
    public static let historyLimit = 50

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    /// A missing file starts empty. All other read/decode/validation errors are surfaced; no
    /// editable empty substitute is returned for a damaged or inaccessible existing file.
    public init(fileURL: URL? = nil) throws {
        self.fileURL = fileURL
        guard let fileURL else { metadata = SharedLibraryMetadata(); diskBaseline = nil; return }
        guard fileURL.isFileURL else { throw SharedLibraryError.invalidFileURL }
        guard let data = try Self.readDisk(fileURL) else {
            metadata = SharedLibraryMetadata(); diskBaseline = nil; return
        }
        let header: SharedLibraryHeader
        do { header = try JSONDecoder().decode(SharedLibraryHeader.self, from: data) }
        catch { throw SharedLibraryError.corruptedMetadata(error.localizedDescription, presentationCode: "metadata.failure.decoding", arguments: WorkflowIssue.causeArguments(for: error)) }
        guard [1, 2, 3].contains(header.schema) else { throw SharedLibraryError.unsupportedSchema(header.schema) }
        try Self.rejectUnknownFields(data, schema: header.schema)
        let envelope: SharedLibraryEnvelope
        do { envelope = try JSONDecoder().decode(SharedLibraryEnvelope.self, from: data) }
        catch { throw SharedLibraryError.corruptedMetadata(error.localizedDescription, presentationCode: "metadata.failure.decoding", arguments: WorkflowIssue.causeArguments(for: error)) }
        try Self.validate(envelope.metadata)
        metadata = envelope.metadata
        diskBaseline = data; diskSchema = header.schema
    }

    /// Empty sets mean no constraint. Values within one dimension are OR; dimensions are AND.
    /// Text words must all match title, detail, or current user-tag names.
    public func matches(_ item: SharedLibraryItem, query: SharedLibraryQuery, context: SharedLibraryQueryContext = .init()) -> Bool {
        guard (try? query.scope?.validate()) != nil || query.scope == nil,
              (try? query.properties?.validate()) != nil || query.properties == nil,
              (try? query.facts?.validate()) != nil || query.facts == nil else { return false }
        if query.scope != nil || query.properties?.isEmpty == false {
            guard item.assetFacts?.matches(scope: query.scope, properties: query.properties, context: context) == true else { return false }
        }
        // Scope/permission/property checks above are never branches of the OR.
        guard query.allTagIDs.union(query.anyTagIDs).isSubset(of: Set(metadata.tags.keys)) else { return false }
        let ids = metadata.tagAssignments[item.key] ?? []
        let hasTags = !query.kinds.isEmpty || !query.roles.isEmpty || !query.inputs.isEmpty || !query.outputs.isEmpty
            || !query.contentKinds.isEmpty || !query.readiness.isEmpty || !query.compatibility.isEmpty
            || !query.allTagIDs.isEmpty || !query.anyTagIDs.isEmpty || query.facts?.isEmpty == false
        let tagMatch = (query.facts?.matches(item.facts) ?? true) && (query.kinds.isEmpty || query.kinds.contains(item.kind))
            && (query.roles.isEmpty || query.roles.contains(item.role))
            && (query.inputs.isEmpty || !query.inputs.isDisjoint(with: item.inputs))
            && (query.outputs.isEmpty || !query.outputs.isDisjoint(with: item.outputs))
            && (query.contentKinds.isEmpty || item.contentKind.map(query.contentKinds.contains) == true)
            && (query.readiness.isEmpty || query.readiness.contains(item.readiness))
            && (query.compatibility.isEmpty || query.compatibility.contains(SharedLibraryCompatibility(item.compatible)))
            && query.allTagIDs.isSubset(of: ids)
            && (query.anyTagIDs.isEmpty || !query.anyTagIDs.isDisjoint(with: ids))
        let words = query.text.split(whereSeparator: \.isWhitespace)
        let haystack = ([item.title, item.detail, item.assetFacts?.note ?? ""] + ids.compactMap { metadata.tags[$0]?.name }).joined(separator: " ")
        let textMatch = words.allSatisfy { haystack.localizedStandardContains(String($0)) }
        if query.textTagCombination == .any, !words.isEmpty, hasTags { return textMatch || tagMatch }
        // Empty branches are ignored; with zero conditions the legal scope stays visible.
        return textMatch && tagMatch
    }

    public func filter(_ items: [SharedLibraryItem], query: SharedLibraryQuery, context: SharedLibraryQueryContext = .init()) -> [SharedLibraryItem] {
        items.filter { matches($0, query: query, context: context) }
    }

    public func filter(_ items: [SharedLibraryItem], savedQueryID: UUID, context: SharedLibraryQueryContext = .init()) throws -> [SharedLibraryItem] {
        guard let query = metadata.savedQueries[savedQueryID]?.query else { throw SharedLibraryError.missingQuery }
        return filter(items, query: query, context: context)
    }

    public func createTags(_ names: [String]) throws -> [UUID] {
        let ids = names.map { _ in UUID() }
        try change { value in
            for (id, raw) in zip(ids, names) {
                let name = try Self.name(raw, maximum: 32)
                guard !value.tags.values.contains(where: { Self.sameBytes($0.name, name) }) else {
                    throw SharedLibraryError.duplicateName(name)
                }
                value.tags[id] = SharedLibraryTag(id: id, name: name)
            }
        }
        return ids
    }

    public func renameTags(_ names: [UUID: String]) throws {
        try change { value in
            for (id, raw) in names {
                guard var tag = value.tags[id] else { throw SharedLibraryError.missingTag }
                tag.name = try Self.name(raw, maximum: 32)
                value.tags[id] = tag
            }
        }
    }

    public func deleteTags(_ ids: Set<UUID>) throws {
        try change { value in
            guard ids.allSatisfy({ value.tags[$0] != nil }) else { throw SharedLibraryError.missingTag }
            for saved in value.savedQueries.values {
                if !ids.isDisjoint(with: saved.query.allTagIDs.union(saved.query.anyTagIDs)) {
                    throw SharedLibraryError.tagInSavedQuery
                }
            }
            for id in ids { value.tags.removeValue(forKey: id) }
            for key in value.tagAssignments.keys {
                value.tagAssignments[key]?.subtract(ids)
                if value.tagAssignments[key]?.isEmpty == true { value.tagAssignments.removeValue(forKey: key) }
            }
        }
    }

    public func applyCollectionOrganization(_ request: WorkflowAssetCollectionRequest, runs: [WorkflowRun]) throws {
        let keys = Set(try request.sources.map { try $0.metadataKey(owner: request.owner, runs: runs) })
        if let folder = request.folderID { try addMembers(keys, to: folder) }
        if let tags = request.tagIDs, !tags.isEmpty { try addTags(tags, to: keys) }
    }

    public func addTags(_ ids: Set<UUID>, to keys: Set<String>) throws {
        try change { value in
            guard ids.allSatisfy({ value.tags[$0] != nil }) else { throw SharedLibraryError.missingTag }
            for key in keys { value.tagAssignments[key, default: []].formUnion(ids) }
        }
    }

    public func removeTags(_ ids: Set<UUID>, from keys: Set<String>) throws {
        try change { value in
            guard ids.allSatisfy({ value.tags[$0] != nil }) else { throw SharedLibraryError.missingTag }
            for key in keys {
                value.tagAssignments[key]?.subtract(ids)
                if value.tagAssignments[key]?.isEmpty == true { value.tagAssignments.removeValue(forKey: key) }
            }
        }
    }

    /// Explicit one-time import. Exact, case-sensitive names are reused; Unicode is trimmed
    /// without normalization. Invalid input fails the entire batch and leaves the key unmarked.
    public func importLegacyTags(_ names: [String], for key: String) throws {
        guard !metadata.importedLegacyKeys.contains(key) else { return }
        try change { value in
            var seen: Set<Data> = []
            for raw in names {
                let name = try Self.name(raw, maximum: 32)
                guard seen.insert(Data(name.utf8)).inserted else { throw SharedLibraryError.duplicateName(name) }
                let id: UUID
                if let existing = value.tags.values.first(where: { Self.sameBytes($0.name, name) }) { id = existing.id }
                else {
                    id = UUID()
                    value.tags[id] = SharedLibraryTag(id: id, name: name)
                }
                value.tagAssignments[key, default: []].insert(id)
            }
            value.importedLegacyKeys.insert(key)
        }
    }

    /// The active UI uses this single transaction for ordinary edits AND explicit legacy
    /// integration. Legacy snapshots are never read/unioned by the store on ordinary browsing.
    /// All names, assignments, markers and this edit share one durable write and one Undo.
    public func editOrganizationTags(expected: SharedLibraryTagEditBaseline,
        add: Set<UUID> = [], remove: Set<UUID> = [], createNames: [String] = [],
        selectedLegacyNames: [String: [String]] = [:], confirmIntegration: Set<String> = []) throws {
        let keys = Set(expected.assignments.keys)
        guard !keys.isEmpty, Set(selectedLegacyNames.keys).isSubset(of: confirmIntegration),
              confirmIntegration.isSubset(of: keys), add.isDisjoint(with: remove) else { throw SharedLibraryError.invalidReference }
        try change { value in
            for key in keys {
                guard value.tagAssignments[key, default: []] == expected.assignments[key],
                      value.importedLegacyKeys.contains(key) == expected.integratedKeys.contains(key) else { throw SharedLibraryError.staleTagEdit }
            }
            for id in add.union(remove) {
                guard let tag = expected.tags[id], value.tags[id] == tag else { throw SharedLibraryError.staleTagEdit }
            }
            @MainActor func resolve(_ names: [String]) throws -> Set<UUID> {
                var result = Set<UUID>(), seen = Set<Data>()
                for raw in names {
                    let name = try Self.name(raw, maximum: 32)
                    guard seen.insert(Data(name.utf8)).inserted else { throw SharedLibraryError.duplicateName(name) }
                    let id: UUID
                    if let tag = value.tags.values.first(where: { Self.sameBytes($0.name, name) }) { id = tag.id }
                    else { id = UUID(); value.tags[id] = .init(id: id, name: name) }
                    result.insert(id)
                }
                return result
            }
            let created = try resolve(createNames)
            for key in keys {
                if confirmIntegration.contains(key), !value.importedLegacyKeys.contains(key) {
                    value.tagAssignments[key, default: []].formUnion(try resolve(selectedLegacyNames[key] ?? []))
                    value.importedLegacyKeys.insert(key)
                }
                value.tagAssignments[key, default: []].formUnion(add.union(created))
                value.tagAssignments[key]?.subtract(remove)
                if value.tagAssignments[key]?.isEmpty == true { value.tagAssignments.removeValue(forKey: key) }
            }
        }
    }

    public func createFolder(name: String, parentID: UUID? = nil) throws -> UUID {
        let id = UUID()
        try change { value in
            value.folders[id] = SharedLibraryFolder(id: id, name: try Self.name(name, maximum: 80), parentID: parentID)
        }
        return id
    }

    public func renameFolder(_ id: UUID, to name: String) throws {
        try change { value in
            guard var folder = value.folders[id] else { throw SharedLibraryError.missingFolder }
            folder.name = try Self.name(name, maximum: 80)
            value.folders[id] = folder
        }
    }

    public func moveFolder(_ id: UUID, under parentID: UUID?) throws {
        try change { value in
            guard var folder = value.folders[id] else { throw SharedLibraryError.missingFolder }
            folder.parentID = parentID
            value.folders[id] = folder
        }
    }

    /// Deletes a folder and its descendants as organization only; entries and files remain.
    public func deleteFolder(_ id: UUID) throws {
        try change { value in
            guard value.folders[id] != nil else { throw SharedLibraryError.missingFolder }
            var removed: Set<UUID> = [id]
            var changed = true
            while changed {
                changed = false
                for folder in value.folders.values where !removed.contains(folder.id) {
                    if let parent = folder.parentID, removed.contains(parent) {
                        removed.insert(folder.id); changed = true
                    }
                }
            }
            for folderID in removed { value.folders.removeValue(forKey: folderID) }
        }
    }

    public func addMembers(_ keys: Set<String>, to folderID: UUID) throws {
        try change { value in
            guard value.folders[folderID] != nil else { throw SharedLibraryError.invalidMembership }
            value.folders[folderID]?.memberKeys.formUnion(keys)
        }
    }

    public func removeMembers(_ keys: Set<String>, from folderID: UUID) throws {
        try change { value in
            guard value.folders[folderID] != nil else { throw SharedLibraryError.invalidMembership }
            value.folders[folderID]?.memberKeys.subtract(keys)
        }
    }

    public func createSavedQuery(name: String, query: SharedLibraryQuery) throws -> UUID {
        let id = UUID()
        try change { value in
            value.savedQueries[id] = SharedLibrarySavedQuery(id: id, name: try Self.name(name, maximum: 80), query: query)
        }
        return id
    }

    public func updateSavedQuery(_ id: UUID, name: String, query: SharedLibraryQuery) throws {
        try change { value in
            guard var saved = value.savedQueries[id] else { throw SharedLibraryError.missingQuery }
            saved.name = try Self.name(name, maximum: 80)
            saved.query = query
            value.savedQueries[id] = saved
        }
    }

    public func deleteSavedQuery(_ id: UUID) throws {
        try change { value in
            guard value.savedQueries.removeValue(forKey: id) != nil else { throw SharedLibraryError.missingQuery }
        }
    }

    /// One explicit save, one durable write and one Undo. The caller validates its
    /// captured live owner immediately before this synchronous transaction.
    public func saveRuntimeAnnotation(identity: WorkflowValueIdentity, expected: WorkflowValueAnnotation?, value: WorkflowValueAnnotation) throws {
        try value.validate()
        try change { metadata in
            guard metadata.runtimeAnnotations[identity.storageKey] == expected else { throw SharedLibraryError.staleAnnotation }
            metadata.runtimeAnnotations[identity.storageKey] = value
        }
    }

    public func undo() throws {
        guard let prior = undoStack.last else { return }
        try persist(prior)
        undoStack.removeLast(); redoStack.append(metadata)
        if redoStack.count > Self.historyLimit { redoStack.removeFirst() }
        metadata = prior
    }

    public func redo() throws {
        guard let next = redoStack.last else { return }
        try persist(next)
        redoStack.removeLast(); undoStack.append(metadata)
        if undoStack.count > Self.historyLimit { undoStack.removeFirst() }
        metadata = next
    }

    private func change(_ body: (inout SharedLibraryMetadata) throws -> Void) throws {
        var next = metadata
        try body(&next)
        try Self.validate(next)
        guard next != metadata else { return }
        try persist(next)
        undoStack.append(metadata)
        if undoStack.count > Self.historyLimit { undoStack.removeFirst() }
        redoStack.removeAll()
        metadata = next
    }

    private func persist(_ value: SharedLibraryMetadata) throws {
        let data = try JSONEncoder().encode(SharedLibraryEnvelope(schema: 3, metadata: value))
        guard data.count <= 8 * 1_024 * 1_024 else {
            throw SharedLibraryError.limitExceeded("file exceeds 8 MiB", presentationCode: "metadata.failure.fileSize")
        }
        guard let fileURL else { return }
        let current = try Self.readDisk(fileURL)
        guard current == diskBaseline else { throw SharedLibraryError.externalChange }
        if diskSchema < 3, let original = diskBaseline {
            let backup = diskSchema == 1 ? Self.schemaOneBackupURL(for: fileURL) : Self.schemaTwoBackupURL(for: fileURL)
            if let existing = try Self.readDisk(backup) {
                guard existing == original else { throw SharedLibraryError.externalChange }
            } else { try original.write(to: backup, options: .withoutOverwriting) }
            guard try Self.readDisk(fileURL) == original else { throw SharedLibraryError.externalChange }
        }
        try data.write(to: fileURL, options: .atomic)
        diskBaseline = data; diskSchema = 3
    }

    private static func readDisk(_ fileURL: URL) throws -> Data? {
        guard fileURL.isFileURL else { throw SharedLibraryError.invalidFileURL }
        do {
            let size = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber
            if let size, size.intValue > 8 * 1_024 * 1_024 {
                throw SharedLibraryError.limitExceeded("file exceeds 8 MiB", presentationCode: "metadata.failure.fileSize")
            }
            let data = try Data(contentsOf: fileURL)
            guard data.count <= 8 * 1_024 * 1_024 else {
                throw SharedLibraryError.limitExceeded("file exceeds 8 MiB", presentationCode: "metadata.failure.fileSize")
            }
            return data
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain
                && (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError) {
                return nil
            }
            throw error
        }
    }

    /// Reject schema-1 fields we do not understand, so an edit cannot silently erase them.
    private static func rejectUnknownFields(_ data: Data, schema: Int) throws {
        let rootObject: Any
        do { rootObject = try JSONSerialization.jsonObject(with: data) }
        catch { throw SharedLibraryError.corruptedMetadata(error.localizedDescription, presentationCode: "metadata.failure.decoding", arguments: WorkflowIssue.causeArguments(for: error)) }
        guard let root = rootObject as? [String: Any], let body = root["metadata"] as? [String: Any] else {
            throw SharedLibraryError.corruptedMetadata("invalid envelope", presentationCode: "metadata.failure.envelope")
        }
        try checkFields(root, allowed: ["schema", "metadata"])
        try checkFields(body, allowed: Set(["tags", "folders", "savedQueries", "tagAssignments", "importedLegacyKeys"]).union(schema >= 3 ? ["runtimeAnnotations"] : []))
        if let annotations = body["runtimeAnnotations"] {
            for annotation in try encodedValues(annotations) {
                guard let fields = annotation as? [String: Any] else { throw SharedLibraryError.corruptedMetadata("invalid runtime annotation", presentationCode: "metadata.failure.annotation") }
                try checkFields(fields, allowed: ["name", "note", "favorite"])
            }
        }
        if let tags = body["tags"] {
            for tag in try encodedValues(tags) {
                guard let fields = tag as? [String: Any] else { throw SharedLibraryError.corruptedMetadata("invalid tag", presentationCode: "metadata.failure.tag") }
                try checkFields(fields, allowed: ["id", "name"])
            }
        }
        if let folders = body["folders"] {
            for folder in try encodedValues(folders) {
                guard let fields = folder as? [String: Any] else { throw SharedLibraryError.corruptedMetadata("invalid folder", presentationCode: "metadata.failure.category") }
                try checkFields(fields, allowed: ["id", "name", "parentID", "memberKeys"])
            }
        }
        if let savedQueries = body["savedQueries"] {
            for saved in try encodedValues(savedQueries) {
                guard let fields = saved as? [String: Any], let query = fields["query"] as? [String: Any] else {
                    throw SharedLibraryError.corruptedMetadata("invalid saved query", presentationCode: "metadata.failure.query")
                }
                try checkFields(fields, allowed: ["id", "name", "query"])
                try checkFields(query, allowed: Set(["text", "kinds", "roles", "inputs", "outputs",
                                                 "contentKinds", "readiness", "compatibility", "allTagIDs", "anyTagIDs"]).union(schema >= 2 ? ["scope", "properties", "textTagCombination", "facts"] : []))
                if let facts = query["facts"] as? [String: Any] { try checkFields(facts, allowed: ["concepts", "producers", "consumers", "formats"]) }
                if let scope = query["scope"] as? [String: Any] {
                    try checkFields(scope, allowed: ["mode", "projectID", "instanceID", "runID", "nodeID", "stepID"])
                }
                if let properties = query["properties"] as? [String: Any] {
                    try checkFields(properties, allowed: ["favorite", "width", "height", "registeredAt", "model", "directParent"])
                    for key in ["width", "height"] {
                        if let fields = properties[key] as? [String: Any] { try checkFields(fields, allowed: ["minimum", "maximum"]) }
                    }
                    if let fields = properties["registeredAt"] as? [String: Any] { try checkFields(fields, allowed: ["start", "end"]) }
                    if let fields = properties["model"] as? [String: Any] { try checkFields(fields, allowed: ["kind", "value", "revision"]) }
                    if let fields = properties["directParent"] as? [String: Any] { try checkFields(fields, allowed: ["projectID", "assetID", "version", "kind", "sha256"]) }
                }
            }
        }
    }

    private static func checkFields(_ object: [String: Any], allowed: Set<String>) throws {
        let unknown = Set(object.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw SharedLibraryError.corruptedMetadata("unknown field: \(unknown.sorted().joined(separator: ", "))", presentationCode: "metadata.failure.unknownField", arguments: ["fields": unknown.sorted().joined(separator: ", ")])
        }
    }

    private static func encodedValues(_ object: Any) throws -> [Any] {
        if let dictionary = object as? [String: Any] { return Array(dictionary.values) }
        if let array = object as? [Any], array.count.isMultiple(of: 2) {
            return stride(from: 1, to: array.count, by: 2).map { array[$0] }
        }
        throw SharedLibraryError.corruptedMetadata("invalid dictionary encoding", presentationCode: "metadata.failure.dictionary")
    }

    private static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    private static func name(_ raw: String, maximum: Int) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty && value.count <= maximum else { throw SharedLibraryError.invalidName }
        return value
    }

    private static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 512
    }

    private static func validate(_ value: SharedLibraryMetadata) throws {
        var objects = value.tags.count + value.folders.count + value.savedQueries.count
            + value.tagAssignments.count + value.importedLegacyKeys.count + value.runtimeAnnotations.count
        for ids in value.tagAssignments.values { objects += ids.count }
        for folder in value.folders.values { objects += folder.memberKeys.count }
        for saved in value.savedQueries.values {
            let query = saved.query
            try query.scope?.validate(); try query.properties?.validate(); try query.facts?.validate()
            if let facts = query.facts { objects += facts.concepts.count + facts.producers.count + facts.consumers.count + facts.formats.count }
            objects += (query.scope == nil ? 0 : 6) + (query.properties == nil ? 0 : 16)
            objects += query.kinds.count + query.roles.count + query.inputs.count + query.outputs.count
                + query.contentKinds.count + query.readiness.count + query.compatibility.count
                + query.allTagIDs.count + query.anyTagIDs.count
        }
        guard objects <= 10_000 else { throw SharedLibraryError.limitExceeded("10,000 metadata objects and relations", presentationCode: "metadata.failure.objects") }
        for (key, annotation) in value.runtimeAnnotations {
            guard WorkflowValueIdentity.isStorageKey(key) else { throw SharedLibraryError.invalidKey }
            try annotation.validate()
        }
        var tagNames: Set<Data> = []
        for (id, tag) in value.tags {
            guard id == tag.id else { throw SharedLibraryError.corruptedMetadata("tag ID mismatch", presentationCode: "metadata.failure.tagID") }
            guard try sameBytes(name(tag.name, maximum: 32), tag.name) else { throw SharedLibraryError.invalidName }
            guard tagNames.insert(Data(tag.name.utf8)).inserted else { throw SharedLibraryError.duplicateName(tag.name) }
        }
        for (key, ids) in value.tagAssignments {
            guard validKey(key) else { throw SharedLibraryError.invalidKey }
            guard ids.allSatisfy({ value.tags[$0] != nil }) else { throw SharedLibraryError.invalidReference }
        }
        guard value.importedLegacyKeys.allSatisfy(validKey) else { throw SharedLibraryError.invalidKey }
        var folderNames: [UUID?: Set<Data>] = [:]
        for (id, folder) in value.folders {
            guard id == folder.id else { throw SharedLibraryError.corruptedMetadata("folder ID mismatch", presentationCode: "metadata.failure.categoryID") }
            guard try sameBytes(name(folder.name, maximum: 80), folder.name) else { throw SharedLibraryError.invalidName }
            // Names are unique within each parent, not across the entire folder tree.
            guard folderNames[folder.parentID, default: []].insert(Data(folder.name.utf8)).inserted else {
                throw SharedLibraryError.duplicateName(folder.name)
            }
            guard folder.memberKeys.allSatisfy(validKey) else { throw SharedLibraryError.invalidKey }
            var ancestor = folder.parentID
            var seen: Set<UUID> = [id]
            var depth = 1
            while let current = ancestor {
                guard seen.insert(current).inserted else { throw SharedLibraryError.folderCycle }
                guard let parent = value.folders[current] else { throw SharedLibraryError.invalidReference }
                depth += 1
                guard depth <= 4 else { throw SharedLibraryError.folderDepth }
                ancestor = parent.parentID
            }
        }
        var queryNames: Set<Data> = []
        for (id, saved) in value.savedQueries {
            guard id == saved.id else { throw SharedLibraryError.corruptedMetadata("query ID mismatch", presentationCode: "metadata.failure.queryID") }
            guard try sameBytes(name(saved.name, maximum: 80), saved.name) else { throw SharedLibraryError.invalidName }
            guard queryNames.insert(Data(saved.name.utf8)).inserted else { throw SharedLibraryError.duplicateName(saved.name) }
            guard saved.query.text.count <= 256 else { throw SharedLibraryError.limitExceeded("query text", presentationCode: "metadata.failure.queryText") }
            let ids = saved.query.allTagIDs.union(saved.query.anyTagIDs)
            guard ids.allSatisfy({ value.tags[$0] != nil }) else { throw SharedLibraryError.invalidReference }
        }
    }
}
