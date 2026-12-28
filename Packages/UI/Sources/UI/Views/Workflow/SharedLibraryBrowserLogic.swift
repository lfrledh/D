import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor enum SharedLibraryBrowserLogic {
    // Asset rows already show the media type beside the dimensions or duration.
    static func rowFooter(_ item: SharedLibraryItem, readiness: String, kind: String) -> String? {
        if item.kind == .asset { return item.readiness == .unknown ? nil : readiness }
        return item.readiness == .unknown ? kind : readiness + " · " + kind
    }

    static func deleteTag(_ id: UUID, store: SharedLibraryStore, state: SharedLibraryBrowserState) throws {
        try store.deleteTags([id])
        state.repairScope(using: store)
    }

    static func deleteFolder(_ id: UUID, store: SharedLibraryStore, state: SharedLibraryBrowserState) throws {
        try store.deleteFolder(id)
        state.repairScope(using: store)
    }

    static func deleteSavedQuery(_ id: UUID, store: SharedLibraryStore, state: SharedLibraryBrowserState) throws {
        try store.deleteSavedQuery(id)
        state.repairScope(using: store)
    }

    static func queryForSaving(
        _ query: SharedLibraryQuery, scope: SharedLibraryBrowserScope,
        store: SharedLibraryStore
    ) throws -> SharedLibraryQuery {
        var saved = query
        switch scope {
        case .all:
            break
        case .saved(let id):
            guard store.metadata.savedQueries[id] != nil else { throw SharedLibraryError.missingQuery }
        case .assets(let category):
            guard saved.kinds.isEmpty || saved.kinds.contains(.asset) else { throw SharedLibraryBrowserIssue.conflictingKindScope }
            saved.kinds = [.asset]
            if category != .all {
                let kinds = Set(WorkflowDataKind.allCases.filter { category.contains($0) })
                if saved.contentKinds.isEmpty { saved.contentKinds = kinds }
                else { saved.contentKinds.formIntersection(kinds) }
                guard !saved.contentKinds.isEmpty else { throw SharedLibraryBrowserIssue.conflictingKindScope }
            }
        case .kind(let kind):
            if !saved.kinds.isEmpty && !saved.kinds.contains(kind) {
                throw SharedLibraryBrowserIssue.conflictingKindScope
            }
            saved.kinds = [kind]
        case .tag(let id):
            guard store.metadata.tags[id] != nil else { throw SharedLibraryError.missingTag }
            saved.allTagIDs.insert(id)
        case .folder:
            throw SharedLibraryBrowserIssue.folderCannotBeSaved
        }
        return saved
    }

    static func visibleEntries(
        _ entries: [SharedLibraryBrowserEntry], store: SharedLibraryStore,
        query: SharedLibraryQuery, scope: SharedLibraryBrowserScope, context: SharedLibraryQueryContext = .init(),
        collectedOnly: Bool = false, sort: SharedLibraryAssetSort = .source
    ) throws -> [SharedLibraryBrowserEntry] {
        let scopeKeys: Set<String>
        switch scope {
        case .all, .assets, .kind, .saved:
            if case .saved(let id) = scope, store.metadata.savedQueries[id] == nil {
                throw SharedLibraryError.missingQuery
            }
            scopeKeys = Set(entries.map(\.id))
        case .tag(let id):
            guard store.metadata.tags[id] != nil else { throw SharedLibraryError.missingTag }
            scopeKeys = Set(entries.filter { store.metadata.tagAssignments[$0.item.key]?.contains(id) == true }.map(\.id))
        case .folder(let id):
            guard let folder = store.metadata.folders[id] else { throw SharedLibraryError.missingFolder }
            scopeKeys = Set(entries.filter { folder.memberKeys.contains($0.item.key) }.map(\.id))
        }
        let result = entries.filter { entry in
            if scope == .all && collectedOnly && !entry.collected { return false }
            guard scopeKeys.contains(entry.id), store.matches(entry.item, query: query, context: context) else { return false }
            if case .assets(let type) = scope {
                return entry.item.kind == .asset && (!collectedOnly || entry.collected) && type.contains(entry.item.contentKind)
            }
            if case .kind(let kind) = scope { return entry.item.kind == kind }
            return true
        }
        guard sort != .source else { return result }
        return result.enumerated().sorted { a, b in
            let order = a.element.item.title.localizedStandardCompare(b.element.item.title)
            if order == .orderedSame { return a.offset < b.offset }
            return sort == .nameAscending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.element)
    }

    static func exportTargetIsCurrent(_ item: SharedLibraryBrowserEntry, visible: [SharedLibraryBrowserEntry],
                                      focused: String?, selected: Set<String>, requireSingleSelection: Bool) -> Bool {
        let isTarget = requireSingleSelection ? selected == [item.id] : (focused == item.id || selected.contains(item.id))
        return isTarget && visible.contains {
            $0.id == item.id && $0.selection == item.selection && $0.metadataSnapshot == item.metadataSnapshot
        }
    }
    static func tagEditEntries(_ ids: Set<String>, in entries: [SharedLibraryBrowserEntry]) -> [SharedLibraryBrowserEntry] {
        entries.filter { ids.contains($0.id) && ($0.runtimeValue == nil || $0.runtimeValue?.annotationIdentity != nil) }
    }

    static func validatedOrganizationKeys(_ entries: [SharedLibraryBrowserEntry], validations: [() throws -> Void]) throws -> Set<String> {
        guard !entries.isEmpty, entries.count == validations.count else { throw SharedLibraryError.staleAnnotation }
        for (entry, validate) in zip(entries, validations) {
            if let runtime = entry.runtimeValue {
                guard runtime.annotationIdentity?.storageKey == entry.item.key else { throw SharedLibraryError.staleAnnotation }
            }
            try validate()
        }
        return Set(entries.map { $0.item.key })
    }

    static let invalidDrop = DIssue("invalidDrop", code: "baseline02.library.invalidDrop")

    static func collectionPayload(_ values: [WorkflowCanvasTransfer], owner: WorkflowAssetLibraryOwner?,
                                  into target: SharedLibraryBrowserScope)
        throws(DIssue) -> (owner: WorkflowAssetLibraryOwner, items: [WorkflowLibraryDropItem]) {
        guard values.count == 1, let payload = values[0].libraryPayload, payload.owner == owner else {
            throw invalidDrop
        }
        if case .folder = target {
            for case .source(.asset(let reference)) in payload.items where reference.projectID != payload.owner.projectID {
                throw invalidDrop
            }
        }
        return payload
    }

    static func validatedDropKeys(_ candidates: [String], entries: [SharedLibraryBrowserEntry]) -> Set<String>? {
        guard !candidates.isEmpty, candidates.count <= 128 else { return nil }
        let known = Set(entries.map(\.id))
        let keys = Set(candidates)
        guard !entries.contains(where: { keys.contains($0.id) && $0.runtimeValue != nil }) else { return nil }
        guard keys.count == candidates.count, keys.allSatisfy({ known.contains($0) }) else { return nil }
        return keys
    }

    static func allows(_ action: SharedLibraryBrowserAction, entry: SharedLibraryBrowserEntry) -> Bool {
        if entry.runtimeValue != nil { return action == .preview || (action == .add && entry.collectionSource != nil) }
        if action == .location {
            switch entry.selection { case .asset, .assetInstance: return true; default: return false }
        }
        if action == .prepare {
            // Unknown asset metadata is not a model preparation request. Preview
            // and location retain their own file access/recovery checks.
            guard entry.item.kind == .model else { return false }
            if entry.item.readiness != .available || entry.item.compatible == false { return true }
            if case .unavailable = entry.selection { return true }
            return false
        }
        guard entry.item.compatible != false, entry.item.readiness != .unsupported else { return false }
        switch entry.selection {
        case .operation(let operationID, let modelID):
            guard !operationID.isEmpty else { return false }
            if action == .use && (entry.item.kind != .model || modelID?.isEmpty != false) { return false }
            let selectable = entry.item.readiness == .available
                || (modelID?.isEmpty == false
                    && (entry.item.readiness == .unprepared || entry.item.readiness == .unknown
                        || (entry.item.kind == .model && entry.item.readiness == .unavailable
                            // Choosing a model opens the exact-file recovery
                            // picker, including when its old binding is stale.
                            // It does not grant execution or change that binding.
                            && (action == .use || (entry.catalogSelection && action == .add)))))
            return selectable && action != .preview
        case .asset, .assetInstance:
            let selectable = entry.item.readiness == .available || entry.item.readiness == .unknown
            return selectable && action != .use
        case .tool:
            return entry.item.readiness == .available && action == .add
        case .unavailable:
            return false
        }
    }

    static func currentEntry(
        key: String, entries: [SharedLibraryBrowserEntry],
        action: SharedLibraryBrowserAction
    ) -> SharedLibraryBrowserEntry? {
        guard let entry = entries.first(where: { $0.id == key }), allows(action, entry: entry) else {
            return nil
        }
        return entry
    }

    static func detailEntry(
        key: String?, entries: [SharedLibraryBrowserEntry]
    ) -> SharedLibraryBrowserEntry? {
        guard let key else { return nil }
        return entries.first { $0.id == key }
    }

    static func canvasTransfer(for entry: SharedLibraryBrowserEntry) -> WorkflowCanvasTransfer? {
        if let source = entry.collectionSource, let facts = entry.item.assetFacts {
            return .library(owner: .init(projectID: facts.projectID, instanceID: facts.instanceID), sources: [source])
        }
        guard allows(.add, entry: entry) else { return nil }
        switch entry.selection {
        case .operation(let id, let modelID): return .operation(id: id, modelID: modelID)
        case .asset(let projectID, let assetID): return .asset(projectID: projectID, assetID: assetID)
        case .assetInstance(let projectID, let instanceID, let assetID):
            return .assetInstance(projectID: projectID, instanceID: instanceID, assetID: assetID)
        case .tool(let reference): return .tool(reference)
        case .unavailable: return nil
        }
    }

    @MainActor static func dragProvider(for current: SharedLibraryBrowserEntry, controller: WorkflowController? = nil) -> NSItemProvider {
        let allowsCanvas: Bool
        switch current.selection {
        case .operation, .tool: allowsCanvas = insertionIssue(for: current, controller: controller, language: nil) == nil
        default: allowsCanvas = true // Assets also serve independent Quick/Chat destinations.
        }
        guard allowsCanvas, let transfer = canvasTransfer(for: current) else {
            return WorkflowCanvasTransfer.keyProvider(current.id)
        }
        return transfer.itemProvider(libraryKey: current.id)
    }

    @MainActor static func insertionFailure(for entry: SharedLibraryBrowserEntry,
                                         controller: WorkflowController?) -> DIssue? {
        guard let controller else { return nil } // Existing explicit Add opens the target first.
        if !controller.canEditCanvas {
            return DIssue("Canvas unavailable", code: "metadata.panel.canvasUnavailable")
        }
        guard case .operation(let id, let modelID) = entry.selection, let modelID else { return nil }
        guard let definition = controller.registry.operation(id)?.definition, definition.modelKind != nil,
              (controller.modelChoices.contains(where: { $0.id == modelID && $0.kind == definition.modelKind })
                || WorkflowModelRoutes.draftChoice(operationID: id, modelID: modelID)?.kind == definition.modelKind) else {
            return DIssue("Model identity changed", code: "metadata.panel.modelIdentityBeforeAdd")
        }
        return nil
    }

    @MainActor static func insertionIssue(for entry: SharedLibraryBrowserEntry,
                                         controller: WorkflowController?, language: UILanguageStore?) -> String? {
        insertionFailure(for: entry, controller: controller).map { sharedLibraryErrorText($0, language: language) }
    }

    static func quickUseAllowed(_ entry: SharedLibraryBrowserEntry) -> Bool {
        allows(.use, entry: entry)
    }
}
