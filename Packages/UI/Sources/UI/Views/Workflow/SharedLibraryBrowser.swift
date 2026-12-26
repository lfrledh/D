import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// One visible receipt follows the existing project-owned request; it never drains
/// or retries work. A replaced owner cannot publish a stale success destination.
struct SharedLibraryCollectionFeedback {
    enum Status: Equatable { case pending, completed, failed(WorkflowIssue), obsolete }
    let requestID: String
    let context: WorkflowLibraryContext
    private(set) var durablyCompleted = false
    @MainActor mutating func acknowledgeCompletion(in controller: WorkflowController?) {
        if status(in: controller) == .completed { durablyCompleted = true }
    }
    @MainActor func status(in controller: WorkflowController?) -> Status {
        guard let controller, context.isCurrent(in: controller),
              case .sources(let sources) = context.source,
              let request = controller.collectionRequests.first(where: { $0.id == requestID }),
              request.owner == controller.assetLibraryOwner, request.sources == sources else { return .obsolete }
        if let error = request.error { return .failed(.init(error, code: request.errorCode, arguments: request.errorArguments ?? [:])) }
        if request.completed { return durablyCompleted || !(controller.isSaving || controller.hasPendingSaves) ? .completed : .pending }
        return .pending
    }
}

enum SharedLibraryBrowserIssue: Error, Equatable {
    case folderCannotBeSaved
    case conflictingKindScope
}

public enum SharedLibraryBrowserSelection: Equatable {
    case operation(id: String, modelID: String?)
    case asset(projectID: UUID, assetID: UUID)
    case assetInstance(projectID: UUID, instanceID: UUID, assetID: UUID)
    case tool(WorkflowToolReference)
    case unavailable(String)
}

// Catalog preparation state is not permission to insert into the current project.
private struct WorkflowLibraryInsertionControllerKey: EnvironmentKey {
    static let defaultValue: WorkflowController? = nil
}
extension EnvironmentValues {
    var workflowLibraryInsertionController: WorkflowController? {
        get { self[WorkflowLibraryInsertionControllerKey.self] }
        set { self[WorkflowLibraryInsertionControllerKey.self] = newValue }
    }
}

public struct SharedLibraryBrowserEntry: Identifiable, Equatable {
    public let item: SharedLibraryItem
    public let selection: SharedLibraryBrowserSelection
    public let facts: [String]
    public let id: String
    public var legacyTags: [String]
    public var legacyFailure: String?
    public var metadataSnapshot: ProjectAssetMetadataSnapshot?
    // An unbound catalog choice configures a draft, not an execution lease.
    // Keep its explicit file-choice route reachable even with ambiguous copies.
    var catalogSelection: Bool
    var runtimeValue: WorkflowLibraryValue? = nil
    var collected = true
    var collectionSource: WorkflowLibrarySource? = nil

    public init(item: SharedLibraryItem, selection: SharedLibraryBrowserSelection, facts: [String] = [], activityID: String? = nil, legacyTags: [String] = [], legacyFailure: String? = nil, metadataSnapshot: ProjectAssetMetadataSnapshot? = nil, catalogSelection: Bool = false) {
        self.item = item
        self.selection = selection
        self.facts = facts
        self.id = activityID ?? item.key
        self.legacyTags = legacyTags; self.legacyFailure = legacyFailure; self.metadataSnapshot = metadataSnapshot
        self.catalogSelection = catalogSelection
    }
}

/// Observe input modality in the owning window. Never consume the event or
/// move logical focus when changing only the keyboard indication.
struct LibraryNavigationObserver: NSViewRepresentable {
    var update: (Bool) -> Void
    final class Marker: NSView {
        var monitor: Any?
        var update: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, !self.isHiddenOrHasHiddenAncestor else { return event }
                if event.type != .keyDown { self.update?(false) }
                else if event.keyCode == 48 && event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                    self.update?(true)
                }
                return event
            }
        }
        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ nsView: Marker, context: Context) { nsView.update = update }
    static func dismantleNSView(_ nsView: Marker, coordinator: ()) { nsView.detach(); nsView.update = nil }
}

public enum SharedLibraryBrowserScope: Hashable {
    case all, assets(WorkflowResourceCategory), kind(SharedLibraryItemKind), tag(UUID), folder(UUID), saved(UUID)
}

enum SharedLibraryAssetSort: String, CaseIterable { case source, nameAscending, nameDescending }

/// The caller owns one instance per browser surface so closing a view does not erase its place.
@MainActor @Observable
public final class SharedLibraryBrowserState {
    public var query: SharedLibraryQuery
    public var draftText: String
    public var collectedOnly = true
    // A compact header reports failures in its corresponding browser.
    fileprivate var issue: WorkflowIssue?
    var assetSort: SharedLibraryAssetSort = .source
    public var operationPath: [String] = []
    var modelModality: CreatorMode?
    var collapsedModelFamilies: Set<String> = []
    var expandedModelFunctions: Set<String> = []
    @ObservationIgnored let modelGroupsCache = SharedModelGroupCache()
    var modelPathMigrated = false
    var modelScrollKey: String { "models:" + (modelModality?.rawValue ?? "all") + (query.text.isEmpty ? "" : ":search") }
    func migrateModelPath() {
        guard !modelPathMigrated else { return }
        modelPathMigrated = true
        modelModality = CreatorMode.allCases.first { mode in operationPath.contains { $0.hasSuffix("/mode:" + mode.rawValue) } }
        if let family = operationPath.last(where: { $0.contains("/family:") }) {
            var position = ScrollPosition(idType: String.self); position.scrollTo(id: family, anchor: .top)
            navigationScrolls[modelScrollKey] = position
        }
    }
    // Browser-owned, bounded navigation positions; dropped with this surface owner.
    var navigationScrolls: [String: ScrollPosition] = [:]
    var previewCache = WorkflowLibraryPreviewCache()
    var thumbnailSize = 190.0
    public var scope: SharedLibraryBrowserScope
    public var selectedKeys: Set<String>
    var tagPresentation = SharedLibraryTagPresentation()
    public var focusedKey: String?

    public init(
        query: SharedLibraryQuery = SharedLibraryQuery(),
        scope: SharedLibraryBrowserScope = .all,
        selectedKeys: Set<String> = [],
        focusedKey: String? = nil
    ) {
        self.query = query; self.draftText = query.text
        self.scope = scope
        self.selectedKeys = selectedKeys
        self.focusedKey = focusedKey
    }

    /// Editing a named query creates a free filter draft, so its name never labels new rules.
    public func setDraftQuery(_ draft: SharedLibraryQuery) {
        if case .saved = scope, draft != query { scope = .all }
        query = draft; draftText = draft.text
    }

    public var hasUnsubmittedText: Bool { draftText != query.text }
    public func submitSearch(hasMarkedText: Bool = false) {
        guard !hasMarkedText else { return }
        var next = query; next.text = String(draftText.prefix(256)); setDraftQuery(next)
    }

    public func selectScope(_ requested: SharedLibraryBrowserScope, using store: SharedLibraryStore) throws {
        switch requested {
        case .all, .assets, .kind:
            scope = requested
        case .tag(let id):
            guard store.metadata.tags[id] != nil else { throw SharedLibraryError.missingTag }
            scope = requested
        case .folder(let id):
            guard store.metadata.folders[id] != nil else { throw SharedLibraryError.missingFolder }
            scope = requested
        case .saved(let id):
            guard let saved = store.metadata.savedQueries[id] else { throw SharedLibraryError.missingQuery }
            query = saved.query; draftText = saved.query.text
            scope = requested
        }
    }

    /// Named queries always evaluate the current Store version, including before onChange runs.
    public func effectiveQuery(using store: SharedLibraryStore) -> SharedLibraryQuery {
        if case .saved(let id) = scope, let saved = store.metadata.savedQueries[id] {
            return saved.query
        }
        return query
    }

    /// Called after local or external metadata changes. Drafts and selected keys are retained.
    public func reconcile(using store: SharedLibraryStore) {
        tagPresentation.observe(tags: store.metadata.tags, requested: query.allTagIDs.union(query.anyTagIDs))
        // Missing conditions and scopes remain explicit; never widen a query on deletion.
        if case .saved(let id) = scope, let saved = store.metadata.savedQueries[id] {
            let wasCommitted = draftText == query.text
            query = saved.query
            if wasCommitted { draftText = saved.query.text }
        }
    }

    public func repairScope(using store: SharedLibraryStore) {
        reconcile(using: store)
    }
}

enum SharedLibraryBrowserAction {
    case use, add, preview, prepare, location
}

enum SharedLibraryBrowserOrganizerItem: Hashable {
    case tag(UUID), folder(UUID), saved(UUID)
}

struct SharedLibraryBrowserRenameDrafts {
    private var values: [SharedLibraryBrowserOrganizerItem: String] = [:]
    var hasDrafts: Bool { !values.isEmpty }

    func text(for item: SharedLibraryBrowserOrganizerItem?, canonical: String) -> String {
        guard let item else { return "" }
        return values[item] ?? canonical
    }

    mutating func set(_ text: String, for item: SharedLibraryBrowserOrganizerItem?) {
        guard let item else { return }
        values[item] = text
    }

    mutating func clear(_ item: SharedLibraryBrowserOrganizerItem) {
        values.removeValue(forKey: item)
    }
}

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

    static let invalidDrop = WorkflowIssue("invalidDrop", code: "baseline02.library.invalidDrop")

    static func collectionPayload(_ values: [WorkflowCanvasTransfer], owner: WorkflowAssetLibraryOwner?,
                                  into target: SharedLibraryBrowserScope)
        throws(WorkflowIssue) -> (owner: WorkflowAssetLibraryOwner, items: [WorkflowLibraryDropItem]) {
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
                                         controller: WorkflowController?) -> WorkflowIssue? {
        guard let controller else { return nil } // Existing explicit Add opens the target first.
        if !controller.canEditCanvas {
            return WorkflowIssue("Canvas unavailable", code: "metadata.panel.canvasUnavailable")
        }
        guard case .operation(let id, let modelID) = entry.selection, let modelID else { return nil }
        guard let definition = controller.registry.operation(id)?.definition, definition.modelKind != nil,
              (controller.modelChoices.contains(where: { $0.id == modelID && $0.kind == definition.modelKind })
                || WorkflowModelRoutes.draftChoice(operationID: id, modelID: modelID)?.kind == definition.modelKind) else {
            return WorkflowIssue("Model identity changed", code: "metadata.panel.modelIdentityBeforeAdd")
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

extension EnvironmentValues {
    @Entry var workflowNodeLibraryActions: AnyView? = nil
}

/// The enclosing 10 pt row owns its hover and selection fill, including when the
/// pointer is over a secondary action. Use the shared feedback for presses only.
struct WorkflowLibraryRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(WorkbenchButtonFeedback(
            shape: WorkbenchControlShape.block,
            isPressed: configuration.isPressed))
    }
}

struct WorkflowLibraryRowFeedback: ViewModifier {
    let selected: Bool
    let focused: Bool
    @Environment(\.workbenchKeyboardFocusVisible) private var keyboardFocusVisible
    var tracksHover = true
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let shape = WorkbenchControlShape.block
        content
            .background(selected ? palette.ink(WorkbenchDesign.Ink.listSelected) : .clear, in: shape)
            .modifier(WorkbenchGestureFeedback(shape: shape, ink: palette.foregroundColor,
                hoverOpacity: tracksHover ? WorkbenchDesign.Ink.hover : 0, focusOverride: focused,
                observesPress: tracksHover))
            .overlay(alignment: .leading) {
                if focused && keyboardFocusVisible { Capsule().fill(palette.accentColor).frame(width: WorkbenchDesign.Control.focusMarkerWidth, height: WorkbenchDesign.Control.labelIndicatorHeight).allowsHitTesting(false) }
            }
    }
}

@MainActor
public struct SharedLibraryBrowser: View {
    private let initialEntries: [SharedLibraryBrowserEntry]
    private var headerEntryProvider: (() -> [SharedLibraryBrowserEntry])?
    // A toolbar shares selection and commands with the actual browser. It does
    // not project every frozen runtime value during window layout. Editors still
    // resolve the current complete entries, retaining their exact validation.
    private var entries: [SharedLibraryBrowserEntry] {
        guard headerOnly else { return initialEntries }
        guard showFilters || showOrganizer || showTags || tagRequest != nil || compactDetailKey != nil else { return [] }
        return headerEntryProvider?() ?? initialEntries
    }
    private let store: SharedLibraryStore
    private let compact: Bool
    private let onCollect: (([SharedLibraryBrowserEntry], Bool) -> Void)?
    private let onUse: (SharedLibraryBrowserEntry) -> Void
    private let onAdd: (SharedLibraryBrowserEntry) -> Void
    private let onPreview: (SharedLibraryBrowserEntry) -> Void
    private let onExternalCopy: ((SharedLibraryBrowserEntry) -> Void)?
    private let onExport: ((SharedLibraryBrowserEntry, @escaping () -> Bool) -> Void)?
    private let readPreview: (@MainActor @Sendable (SharedLibraryBrowserEntry) async throws -> ProjectReadOnlyContent)?
    private let onLocation: (SharedLibraryBrowserEntry) -> Void
    private let onPrepare: (SharedLibraryBrowserEntry) -> Void
    private let onImport: () -> Void
    private let allowsImport: Bool
    private let canvasMode: WorkflowCanvasLibraryMode?
    private let scopeDescription: String
    private let importTargetDescription: String
    private let queryContext: SharedLibraryQueryContext
    private let annotationSave: (SharedLibraryBrowserEntry) -> SharedLibraryAnnotationSave?
    private let tagValidation: (SharedLibraryBrowserEntry) -> (() throws -> Void)
    private var captureFileImport: (() -> WorkbenchAssetImportCommand?)?
    private var headerOnly = false
    private var selectingQuickModel = false
    private var pickerInventory: ModelLibrarySnapshot?

    private var downloadNeeded: (String, String) -> Bool = { _, _ in false }
    private var pickerReason: (SharedLibraryBrowserEntry) -> String? = { _ in nil }
    private var pickerIdentity: String?
    private var preferredOperation: String?
    private var acceptsFunction: (String, String) -> Bool = { _, _ in true }
    private var requiresFiles: (String) -> Bool = { _ in false }
    func quickModelSelection(_ value: Bool, current: String? = nil, inventory: ModelLibrarySnapshot? = nil,
                             reason: @escaping (SharedLibraryBrowserEntry) -> String? = { _ in nil },
                             preferred: String? = nil,
                             download: @escaping (String, String) -> Bool = { _, _ in false },
                             accepts: @escaping (String, String) -> Bool = { _, _ in true },
                             needsFiles: @escaping (String) -> Bool = { _ in false }) -> Self {
        var copy = self
        copy.selectingQuickModel = value
        copy.pickerInventory = inventory
        if value { copy.pickerReason = reason; copy.downloadNeeded = download; copy.pickerIdentity = current; copy.preferredOperation = preferred; copy.acceptsFunction = accepts; copy.requiresFiles = needsFiles }
        return copy
    }

    private func modelFunctions(_ entry: SharedLibraryBrowserEntry) -> [WorkflowOperationDefinition] {
        guard case .operation(_, let id?) = entry.selection else { return [] }
        var functions = SharedModelLibraryCard.functions(entry).filter { acceptsFunction($0.id, id) }
        if isCurrentChoice(entry), let preferredOperation {
            functions.removeAll { $0.id == preferredOperation }
        }
        if let preferredOperation, let i = functions.firstIndex(where: { $0.id == preferredOperation }), i != 0 {
            let preferred = functions.remove(at: i)
            functions.insert(preferred, at: 0)
        }
        return functions
    }

    private func needsDownload(_ entry: SharedLibraryBrowserEntry) -> Bool {
        guard selectingQuickModel, entry.item.readiness != .available,
              case .operation(let op, let id?) = entry.selection else { return false }
        return downloadNeeded(op, id)
    }
    private func useTitle(_ entry: SharedLibraryBrowserEntry) -> String {
        if needsDownload(entry) { return workflowText(language, "workflow.node.prepare.download") + "…" }
        if case .operation(_, let id?) = entry.selection, requiresFiles(id) || entry.item.readiness != .available {
            return workflowText(language, "library.locateModel")
        }
        return workflowText(language, "library.useModel")
    }

    @Environment(\.dLanguageStore) private var language
    @Environment(\.workflowNodeLibraryActions) private var nodeLibraryActions
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var colorScheme
    private var canvasNodeList: Bool { compact && (canvasMode == .nodes || canvasMode == .programs) }
    private func sidebarFont(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * CGFloat(displayPreferences.textPointSize) / WorkbenchDesign.Font.body, weight: weight)
    }
    private var sidebarPalette: WorkbenchPalette { displayPreferences.resolvedAppearance.palette(for: colorScheme) }
    @Environment(\.workflowLibraryContext) private var workflowContext
    @Environment(\.workflowLibraryInsertionController) private var insertionController
    @State private var state: SharedLibraryBrowserState
    @State private var commandScope = WorkbenchCommandScope()
    @Environment(\.workbenchContentVisible) private var contentVisible
    @State private var featureHelp = WorkbenchHelpStore()
    @State private var showFilters = false
    @State private var saveQueryRequest: SharedLibrarySaveQueryRequest?
    @State private var showOrganizer = false
    @State private var compactDetailKey: String?
    @Environment(\.workflowContainerNavigation) private var containerNavigation
    @State private var collectionNotice: String?
    @State private var collectionNoticeCode: String?
    @State private var collectedLocation: WorkflowLibraryContext?
    @State private var collectionFeedback: SharedLibraryCollectionFeedback?
    @State private var collectionNoticeIntent: UUID?
    private var errorMessage: WorkflowIssue? {
        get { state.issue }
        nonmutating set { state.issue = newValue }
    }
    private struct TagRequest: Identifiable {
        let id = UUID()
        let targets: [SharedLibraryTagTarget]
        let validations: [() throws -> Void]
        var add: Set<UUID> = []
        var remove: Set<UUID> = []
    }
    @State private var tagRequest: TagRequest?
    @State private var tab: OrganizerTab = .tags
    @State private var newName = ""
    @State private var renameDrafts = SharedLibraryBrowserRenameDrafts()
    @State private var selectedTagID: UUID?
    @State private var selectedFolderID: UUID?
    @FocusState private var searchFocused: Bool
    @State private var keyboardNavigation = false
    @FocusState private var entryKeyboardFocus: String?
    @State private var showTags = false
    @State private var tagSearch = ""
    @State private var selectedQueryID: UUID?
    @State private var parentID: UUID?
    @State private var modelResultsWidth: CGFloat = 0

    public init(
        entries: [SharedLibraryBrowserEntry], store: SharedLibraryStore, compact: Bool = false, allowsImport: Bool = true, canvasMode: WorkflowCanvasLibraryMode? = nil, scopeDescription: String = "", importTargetDescription: String = "",
        state: SharedLibraryBrowserState? = nil,
        onCollect: (([SharedLibraryBrowserEntry], Bool) -> Void)? = nil,
        onUse: @escaping (SharedLibraryBrowserEntry) -> Void,
        onAdd: @escaping (SharedLibraryBrowserEntry) -> Void,
        onPreview: @escaping (SharedLibraryBrowserEntry) -> Void,
        onExternalCopy: ((SharedLibraryBrowserEntry) -> Void)? = nil,
        onExport: ((SharedLibraryBrowserEntry, @escaping () -> Bool) -> Void)? = nil,
        readPreview: (@MainActor @Sendable (SharedLibraryBrowserEntry) async throws -> ProjectReadOnlyContent)? = nil,
        onLocation: @escaping (SharedLibraryBrowserEntry) -> Void = { _ in },
        onPrepare: @escaping (SharedLibraryBrowserEntry) -> Void,
        onImport: @escaping () -> Void, onClose: @escaping () -> Void,
        tagValidation: @escaping (SharedLibraryBrowserEntry) -> (() throws -> Void) = { _ in {} },
        queryContext: SharedLibraryQueryContext = .init(), annotationSave: @escaping (SharedLibraryBrowserEntry) -> SharedLibraryAnnotationSave? = { _ in nil }
    ) {
        self._state = State(initialValue: state ?? SharedLibraryBrowserState())
        self.importTargetDescription = importTargetDescription; self.scopeDescription = scopeDescription; self.canvasMode = canvasMode; self.initialEntries = entries; self.store = store; self.compact = compact; self.allowsImport = allowsImport
        self.onCollect = onCollect; self.onUse = onUse; self.onAdd = onAdd; self.onPreview = onPreview; self.onLocation = onLocation
        self.onExport = onExport
        self.onExternalCopy = onExternalCopy; self.readPreview = readPreview
        self.onPrepare = onPrepare; self.onImport = onImport
        self.tagValidation = tagValidation; self.queryContext = queryContext; self.annotationSave = annotationSave
    }

    func importingFiles(_ capture: @escaping () -> WorkbenchAssetImportCommand?) -> Self {
        var copy = self; copy.captureFileImport = capture; return copy
    }
    func headerActionsOnly(_ value: Bool, entries: (() -> [SharedLibraryBrowserEntry])? = nil) -> Self {
        var copy = self; copy.headerOnly = value; copy.headerEntryProvider = entries; return copy
    }

    private var query: SharedLibraryQuery {
        get { state.effectiveQuery(using: store) }
        nonmutating set {
            guard (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
            var next = newValue
            if next.text == query.text { next.text = state.draftText }
            state.setDraftQuery(next)
        }
    }
    private var scope: SharedLibraryBrowserScope { state.scope }
    private var selectedKeys: Set<String> {
        get { state.selectedKeys }
        nonmutating set { state.selectedKeys = newValue }
    }
    private var focusedKey: String? {
        get { state.focusedKey }
        nonmutating set { state.focusedKey = newValue }
    }

    private func word(_ key: String, _ fallback: String = "") -> String {
        workflowText(language, "baseline02.library." + key, fallback: fallback)
    }
    private var tags: [SharedLibraryTag] { store.metadata.tags.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private var folders: [SharedLibraryFolder] { store.metadata.folders.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private var folderTree: [SharedLibraryFolder] {
        var ordered: [SharedLibraryFolder] = []
        func appendChildren(of parent: UUID?) {
            for folder in folders where folder.parentID == parent {
                ordered.append(folder)
                appendChildren(of: folder.id)
            }
        }
        appendChildren(of: nil)
        return ordered
    }
    private var saved: [SharedLibrarySavedQuery] { store.metadata.savedQueries.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private var validSelection: Set<String> { selectedKeys.intersection(Set(entries.map(\.id))) }
    private var selectedTagKeys: Set<String> { Set(SharedLibraryBrowserLogic.tagEditEntries(validSelection, in: entries).map { $0.item.key }) }
    private var selectedMetadataEntries: [SharedLibraryBrowserEntry] { SharedLibraryBrowserLogic.tagEditEntries(validSelection, in: entries) }
    private var selectedMetadataKeys: Set<String> { Set(selectedMetadataEntries.map { $0.item.key }) }
    private var selectedEntry: SharedLibraryBrowserEntry? {
        entries.first { $0.id == focusedKey } ?? entries.first { validSelection.contains($0.id) }
    }
    private var eligibleEntries: [SharedLibraryBrowserEntry] {
        guard let workflowContext else { return entries }
        guard let insertionController, workflowContext.isCurrent(in: insertionController) else { return [] }
        return entries.filter { workflowContext.includes($0) }
    }
    private var visibleResult: Result<[SharedLibraryBrowserEntry], Error> {
        Result {
            let eligible = eligibleEntries
            let search = canvasMode == .nodes ? eligible.map { SharedModelLibraryCard.searchEntry($0, language: language) } : eligible
            let matches = try SharedLibraryBrowserLogic.visibleEntries(search, store: store, query: query, scope: scope, context: queryContext,
                collectedOnly: onCollect != nil && state.collectedOnly && workflowContext == nil,
                sort: onCollect != nil ? state.assetSort : .source)
            let originals = Dictionary(eligible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return matches.compactMap { originals[$0.id] }
        }
    }
    private var visible: [SharedLibraryBrowserEntry] { (try? visibleResult.get()) ?? [] }

    private var exportMenuCommand: WorkbenchGenerationCommand? {
        guard selectedKeys.count == 1, let item = visible.first(where: { selectedKeys.contains($0.id) }) else { return nil }
        return exportCommand(for: item, requireSingleSelection: true)
    }

    private func exportCommand(for item: SharedLibraryBrowserEntry, requireSingleSelection: Bool) -> WorkbenchGenerationCommand? {
        guard contentVisible, item.runtimeValue == nil, item.item.kind == .asset,
              let mediaType = item.metadataSnapshot?.asset.mediaType,
              WorkflowMediaFormat.supportsReadOnlyExport(mediaType), let onExport else { return nil }
        let current: () -> Bool = {
            contentVisible && SharedLibraryBrowserLogic.exportTargetIsCurrent(item, visible: visible, focused: focusedKey,
                selected: selectedKeys, requireSingleSelection: requireSingleSelection)
        }
        return .init(title: CommonText.exportSelectedAssets.text(language), isEnabled: true) {
            guard commandScope.permitsCommands, current() else { return }
            onExport(item, current)
        }
    }

    public var body: some View {
        Group {
        if headerOnly { searchMore.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)) }
        else {
        VStack(spacing: 0) {
            if let errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                    WorkbenchIssueText(raw: errorMessage.reason, key: errorMessage.code, arguments: errorMessage.arguments ?? [:]).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button { self.errorMessage = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(word("dismissError", "关闭错误"))
                }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.red).padding(8)
                    .accessibilityIdentifier("shared-library-error")
            }
            if let collectionNotice {
                HStack {
                    WorkbenchIssueText(raw: collectionNotice, key: collectionNoticeCode).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    Spacer()
                    if let collectedLocation, let containerNavigation {
                        Button(CommonText.showInProjectAssetLibrary.text(language)) { containerNavigation.reveal(collectedLocation) }
                    }
                    Button { self.collectionNotice = nil; collectionNoticeCode = nil; collectedLocation = nil; collectionFeedback = nil; collectionNoticeIntent = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(word("dismissError", "关闭错误"))
                }.padding(8)
            }
            if case .failure(let error) = visibleResult {
                Text(sharedLibraryErrorText(error, language: language)).foregroundStyle(.red).padding(8)
            }
            if workflowContext != nil, eligibleEntries.isEmpty {
                Text(workspaceText(language, "locationEmpty")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).padding(8)
            }
            if compact {
                compactBody
            } else {
                expandedBrowser
            }
        }
        }
        }
        .mediaDrop() { providers, _ in
            guard !headerOnly, contentVisible, providers.count == 1, let provider = providers.first else { return false }
            let custom = provider.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier)
            guard !custom || onCollect != nil else { return false }
            let capturedScope = scope, capturedOwner = insertionController?.assetLibraryOwner
            let command = custom ? nil : captureFileImport?()
            guard custom || command != nil else { return false }
            if let command, !custom {
                do {
                    if let reads = try QuickDropFileRead.beginImages(providers) {
                        Task { @MainActor in
                            do {
                                let files = try await QuickDropFileRead.consume(reads) {
                                    command.isCurrent() && contentVisible && scope == capturedScope
                                }
                                defer { withExtendedLifetime(files) {} }
                                guard files.count == 1, let file = files.first, contentVisible, scope == capturedScope else { return }
                                _ = try await command.perform { (file.url, .copy) }
                            } catch {
                                guard !Task.isCancelled, command.isCurrent(), scope == capturedScope, contentVisible else { return }
                                errorMessage = WorkflowIssue(presenting: error, fallbackCode: "rc.image.unreadable")
                            }
                        }
                        return true
                    }
                } catch { errorMessage = WorkflowIssue(presenting: error, fallbackCode: "rc.image.unreadable"); return false }
            }
            let read = WorkflowCanvasTransfer.beginDataRead(provider, type: custom ? .workflowCanvasItem : .fileURL)
            Task { @MainActor in
                do {
                    if custom {
                        let bytes = try await WorkflowCanvasTransfer.consumeDataRead(read)
                        guard contentVisible, scope == capturedScope, insertionController?.assetLibraryOwner == capturedOwner else { throw SharedLibraryError.staleAnnotation }
                        guard acceptCollectionDrop([try WorkflowCanvasTransfer.decode(bytes)], into: capturedScope) else {
                            if case .folder = capturedScope { return } // Keep the specific folder rejection.
                            throw SharedLibraryError.staleAnnotation
                        }
                    } else if let command {
                        _ = try await command.perform {
                            guard let url = URL(dataRepresentation: try await WorkflowCanvasTransfer.consumeDataRead(read), relativeTo: nil), url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
                            return (url, .copy)
                        }
                    }
                } catch {
                    guard !Task.isCancelled, contentVisible, scope == capturedScope,
                          insertionController?.assetLibraryOwner == capturedOwner,
                          command?.isCurrent() != false else { return }
                    errorMessage = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
                }
            }
            return true
        }
        .background(WorkbenchCommandWindow(scope: commandScope))
        .environment(\.workbenchKeyboardFocusVisible, keyboardNavigation)
        .background(LibraryNavigationObserver { keyboardNavigation = $0 })
        .focusedValue(\.workbenchAssetExport, headerOnly ? nil : exportMenuCommand)
        .onChange(of: entryKeyboardFocus) { _, value in
            if let value, visible.contains(where: { $0.id == value }) { focusedKey = value }
        }
        .onKeyPress(.space) {
            guard !headerOnly, !searchFocused, contentVisible, commandScope.permitsCommands,
                  let entry = selectedEntry, visible.contains(where: { $0.id == entry.id }), canPreview(entry) else { return .ignored }
            dispatch(.preview, key: entry.id); return .handled
        }
        .workflowKeyboardCommands { command in
            guard !headerOnly else { return false }
            switch command {
            case .search: searchFocused = true; return true
            case .tags: showTags = true; return true
            case .preview:
                guard let entry = selectedEntry, visible.contains(where: { $0.id == entry.id }) else { return false }
                dispatch(.preview, key: entry.id); return true
            default: return false
            }
        }
        .environment(\.workbenchHelpStore, featureHelp)
        .workbenchSheet(item: $featureHelp.presentation, title: workflowText(language, "childPanel.name.help"), size: .read) { WorkbenchFeatureGuide(presentation: $0, store: featureHelp).environment(\.dLanguageStore, language) }
        .environment(\.workbenchMenuContext, "library:\(ObjectIdentifier(store)):\(ObjectIdentifier(state)):\(queryContext.projectID?.uuidString ?? "none"):\(queryContext.instanceID?.uuidString ?? "none")")
        .workbenchSheet(item: $saveQueryRequest, title: workflowText(language, "childPanel.name.query"), size: .form) { request in SharedLibrarySaveQuerySheet(request: request, store: store) { saveQueryRequest = nil } }
        .workbenchSheet(isPresented: $showOrganizer, title: workflowText(language, "childPanel.name.organizer"), size: .read) { organizer }
        .workbenchSheet(item: $tagRequest, title: workflowText(language, "canvas.library.editTags"), size: .form) { request in
            SharedLibraryTagEditor(store: store, targets: request.targets, add: request.add, remove: request.remove,
                validateTarget: {
                    for check in request.validations { try check() }
                })
        }
        .workbenchSheet(isPresented: Binding(
            get: { compactDetail != nil },
            set: { if !$0 { compactDetailKey = nil } }
        ), title: compactDetail?.item.title ?? scopeTitle, size: .read) {
            if let entry = compactDetail {
                WorkbenchScrollView { details(entry, showsName: false).padding(12) }
            }
        }
        .onAppear {
            state.reconcile(using: store)
            if canvasMode == .nodes { state.migrateModelPath() }
        }
        .onChange(of: collectionFeedback?.status(in: insertionController)) { _, _ in refreshCollectionFeedback() }
        .onChange(of: store.metadata) { _, _ in state.reconcile(using: store) }
        .onChange(of: headerOnly ? [] : entries) { _, current in
            guard !headerOnly else { return }
            if compactDetailKey != nil,
               SharedLibraryBrowserLogic.detailEntry(key: compactDetailKey, entries: current) == nil {
                self.compactDetailKey = nil
            }
        }
        .onChange(of: selectedKeys) { _, value in
            guard !headerOnly else { return }
            if let focusedKey, value.contains(focusedKey) { return }
            focusedKey = entries.first { value.contains($0.id) }?.id
        }
    }

    private var compactDetail: SharedLibraryBrowserEntry? {
        SharedLibraryBrowserLogic.detailEntry(key: compactDetailKey, entries: entries)
    }

    private var expandedBrowser: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            HStack(alignment: .top, spacing: WorkbenchDesign.Space.composerSide) {
                if !selectingQuickModel {
                    sidebar
                        .frame(width: min(260, width * 0.23))
                        .background(sidebarPalette.ink(WorkbenchDesign.Ink.block), in: WorkbenchControlShape.rounded(WorkbenchDesign.Radius.panel))
                }
                results.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHint(validSelection.isEmpty ? word("choose") : "")
                if !validSelection.isEmpty, let entry = selectedEntry {
                    WorkbenchScrollView {
                        details(entry).padding(.vertical, WorkbenchDesign.Space.block)
                    }
                    .frame(width: min(360, width * (selectingQuickModel ? 0.35 : 0.31)))
                    .transition(.move(edge: .trailing))
                }
            }.modifier(WorkbenchSidebarMotion(expanded: !validSelection.isEmpty))
        }
    }

    private var navigationScroll: Binding<ScrollPosition> {
        let key = canvasMode == .nodes ? state.modelScrollKey : query.text.isEmpty ? state.operationPath.joined(separator: "/") : "search"
        return Binding(get: { state.navigationScrolls[key] ?? ScrollPosition() }, set: { value in
            if state.navigationScrolls[key] == nil, state.navigationScrolls.count >= 32,
               let oldest = state.navigationScrolls.keys.sorted().first { state.navigationScrolls.removeValue(forKey: oldest) }
            state.navigationScrolls[key] = value
        })
    }
    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            searchControls
            if !selectingQuickModel && !validSelection.isEmpty { bulkControls }
            WorkbenchScrollView {
                LazyVStack(spacing: canvasNodeList ? WorkbenchDesign.Space.segmentGap : WorkbenchDesign.Space.iconLabelGap) {
                    if canvasMode == .nodes { modelGroups }
                    else if canvasMode == .programs, query.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                        operationNavigation

                    } else if canvasMode?.resourceCategory != nil { sidebarAssets }
                    else if canvasMode == .programs { ForEach(visible) { entry in programNode(entry) } }
                    else { ForEach(visible) { entry in entryRow(entry, compact: true) } }
                }.padding(.bottom, 16)
            }.scrollPosition(navigationScroll)
            if !selectingQuickModel { searchFooter.layoutPriority(1) }
        }.padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebarAssets: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: WorkbenchDesign.Space.block, alignment: .top), count: WorkbenchDesign.Workflow.assetColumns), alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            ForEach(visible) { entry in sidebarAsset(entry) }
        }
    }

    private func sidebarAsset(_ entry: SharedLibraryBrowserEntry) -> some View {
        let owner = insertionController?.assetLibraryOwner
        let actions = resourceActions(entry).validation {
            contentVisible && insertionController?.assetLibraryOwner == owner
        }
        let kind = entry.item.contentKind
        let media = kind == .image || kind == .images || kind == .video
        let symbol = kind == .audio ? "waveform" : (kind == .text || kind == .document ? "text.alignleft" : "doc")
        let shape = WorkbenchControlShape.block
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .background(sidebarPalette.ink(WorkbenchDesign.Ink.block))
                .overlay {
                    if media, let readPreview {
                        WorkflowLibraryPreview(entry: entry, cache: state.previewCache,
                            pixels: Int(state.thumbnailSize * 2), load: { try await readPreview(entry) }, imageMode: .fill)
                    } else {
                        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                            Image(systemName: symbol).font(.system(size: WorkbenchDesign.Icon.largeAction))
                            Spacer(minLength: 0)
                            Text(entry.item.title).font(sidebarFont(WorkbenchDesign.Font.caption, weight: selectedKeys.contains(entry.id) ? .semibold : .regular)).help(entry.item.title).lineLimit(2)
                        }.padding(WorkbenchDesign.Space.labelInset).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    }
                }
                .clipShape(shape)
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: WorkbenchDesign.Space.segmentGap) {
                        if selectedKeys.contains(entry.id) {
                            WorkbenchMenu(word("more"), keyboardFocusable: true) { actions } label: {
                                Image(systemName: "ellipsis")
                            }.buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Control.compactSide))
                                .help(word("more")).accessibilityLabel(word("more"))
                                .accessibilityIdentifier("shared-library-asset-actions-" + entry.id)
                        }
                        Button {
                            if !selectedKeys.insert(entry.id).inserted { selectedKeys.remove(entry.id) }
                            focusedKey = entry.id
                            entryKeyboardFocus = entry.id
                        } label: {
                            Image(systemName: selectedKeys.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                .frame(minWidth: WorkbenchDesign.Height.control, minHeight: WorkbenchDesign.Height.control)
                        }.buttonStyle(WorkbenchIconButtonStyle())
                            .accessibilityLabel(selectedKeys.contains(entry.id) ? word("deselect") : word("select"))
                    }
                }
            if media { Text(entry.item.title).font(sidebarFont(WorkbenchDesign.Font.caption, weight: selectedKeys.contains(entry.id) ? .semibold : .regular)).help(entry.item.title).lineLimit(1).padding(.leading, WorkbenchDesign.Space.segmentGap) }
            assignedTagButtons(entry)
        }
        .modifier(WorkflowLibraryRowFeedback(selected: selectedKeys.contains(entry.id), focused: entryKeyboardFocus == entry.id))
        .onTapGesture(count: 2) { if canPreview(entry) { dispatch(.preview, key: entry.id) } }
        .onTapGesture { selectedKeys = [entry.id]; focusedKey = entry.id; entryKeyboardFocus = entry.id }
        .focusable().focused($entryKeyboardFocus, equals: entry.id).focusEffectDisabled()
        .onKeyPress(.return) {
            guard entryKeyboardFocus == entry.id else { return .ignored }
            selectedKeys = [entry.id]
            focusedKey = entry.id
            return .handled
        }
        .onKeyPress(.space) {
            guard entryKeyboardFocus == entry.id, canPreview(entry) else { return .ignored }
            dispatch(.preview, key: entry.id)
            return .handled
        }
        .help(entry.item.title + "\n" + workflowText(language, "canvas.assets.hint"))
        .workbenchContextMenu(shape: .block, beforeOpen: { selectForMenu(entry) }) { actions }
        .workflowLocalDrag { dragProvider(for: entry.id) } preview: { dragPreview(for: entry.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(entry.item.title)
        .accessibilityActions {
            ForEach(actions.accessibleLeaves, id: \.id) { item in
                Button(item.title) { if item.enabled && item.isCurrent() { item.action?() } }
                    .disabled(!item.enabled)
            }
        }
        .accessibilityIdentifier("shared-library-entry-" + entry.id)
    }

    private var showsResourceGrid: Bool {
        scope == .assets(.image) || scope == .assets(.video) || canvasMode == .image || canvasMode == .video || (canvasMode == nil && query.contentKinds.count == 1 && (query.contentKinds.contains(.image) || query.contentKinds.contains(.video)))
    }

    private var resourceGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [.init(.adaptive(minimum: state.thumbnailSize), spacing: 10)], spacing: 10) {
                ForEach(visible) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        Color.clear.aspectRatio(1.5, contentMode: .fit)
                            .background(sidebarPalette.ink(WorkbenchDesign.Ink.block))
                            .overlay {
                                if let readPreview {
                                    WorkflowLibraryPreview(entry: entry, cache: state.previewCache, pixels: Int(state.thumbnailSize * 2),
                                        load: { try await readPreview(entry) }, imageMode: .fill)
                                } else {
                                    Image(systemName: WorkflowResourceCategory.libraryKind(entry.item.contentKind).symbol)
                                }
                            }
                            .clipShape(WorkbenchControlShape.block)
                        Text(entry.item.title).font(.callout.weight(selectedKeys.contains(entry.id) ? .semibold : .medium)).lineLimit(2).help(entry.item.title)
                        assetSummary(entry)
                    }
                    .overlay(alignment: .topTrailing) {
                        Button {
                            if !selectedKeys.insert(entry.id).inserted { selectedKeys.remove(entry.id) }
                        } label: {
                            Image(systemName: selectedKeys.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                .padding(5).background(.regularMaterial, in: Circle())
                        }
                        .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
                        .accessibilityLabel(selectedKeys.contains(entry.id) ? word("deselect") : workflowText(language, "container.select"))
                    }
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(WorkbenchItemFeedback(selected: selectedKeys.contains(entry.id), focused: entryKeyboardFocus == entry.id, shape: .rounded(12)))
                        .onTapGesture(count: 2) { dispatch(.preview, key: entry.id) }
                        .onTapGesture { selectedKeys = [entry.id]; focusedKey = entry.id; entryKeyboardFocus = entry.id }
                        .focusable().focused($entryKeyboardFocus, equals: entry.id).focusEffectDisabled().onKeyPress(.space) { dispatch(.preview, key: entry.id); return .handled }
                        .workbenchContextMenu(shape: .rounded(12), beforeOpen: { selectForMenu(entry) }) { resourceActions(entry) }.workflowLocalDrag { dragProvider(for: entry.id) } preview: { dragPreview(for: entry.id) }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("shared-library-entry-" + entry.id)
                }
            }
        }
    }

    private var modelGroups: some View {
        let models = visible.filter { $0.item.kind == .model && (state.modelModality == nil || SharedModelLibraryCard.descriptor($0)?.modality == state.modelModality) }
        let modes = state.modelGroupsCache.tree(models, language: language, inventory: pickerInventory)
        return VStack(alignment: .leading, spacing: canvasNodeList ? WorkbenchDesign.Space.block : WorkbenchDesign.Space.groupInset) {
            if selectingQuickModel {
                let sorted = models.map { ($0, PickerModelFacts(entry: $0, inventory: pickerInventory)) }
                    .sorted { (pickerReason($0.0) == nil ? $0.1.rank : 4) < (pickerReason($1.0) == nil ? $1.1.rank : 4) }
                ForEach(sorted, id: \.0.id) { entry, facts in
                    modelCard(entry, facts: facts).fixedSize(horizontal: false, vertical: true)
                }
            } else {
            modelTypeFilter
            ForEach(modes) { mode in
                if state.modelModality == nil { Text(mode.title).font(canvasNodeList ? sidebarFont(WorkbenchDesign.Font.caption, weight: .semibold) : .title3).foregroundStyle(canvasNodeList ? AnyShapeStyle(.workbenchDetail) : AnyShapeStyle(.primary)).frame(maxWidth: .infinity, alignment: .leading) }
                ForEach(mode.children?.contains(where: { $0.entry != nil }) == true ? [mode] : mode.children ?? []) { group in
                    modelFamily(group)
                }
            }
            }
            if models.isEmpty { Text(word("empty", "没有符合条件的条目")).foregroundStyle(.workbenchDetail) }
        }.scrollTargetLayout().frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { modelResultsWidth = $0 }
    }
    private func modelFamily(_ group: WorkflowOperationTree) -> some View {
        let leaves = group.children?.compactMap(\.entry) ?? []
        let open = !state.collapsedModelFamilies.contains(group.id) || !query.text.isEmpty
        return VStack(alignment: .leading, spacing: canvasNodeList ? WorkbenchDesign.Space.segmentGap : WorkbenchDesign.Space.labelInset) {
            Button {
                if !state.collapsedModelFamilies.insert(group.id).inserted { state.collapsedModelFamilies.remove(group.id) }
            } label: {
                HStack { Text(group.title + " (" + String(leaves.count) + ")").font(canvasNodeList ? sidebarFont(WorkbenchDesign.Font.caption, weight: .semibold) : .headline); Spacer(); Image(systemName: open ? "chevron.down" : "chevron.right") }
            }.buttonStyle(WorkbenchGlassButtonStyle())
            if open && canvasNodeList {
                ForEach(leaves) { entry in modelCard(entry) }
            } else if open {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: modelResultsWidth >= 572 ? 280 : 1), spacing: 12, alignment: .top), count: modelResultsWidth >= 572 ? 2 : 1), alignment: .leading, spacing: 10) {
                    ForEach(leaves) { entry in modelCard(entry) }
                }
            }
        }.id(group.id)
    }
    private var modelTypeFilter: some View {
        let modes: [CreatorMode] = [.text, .image, .video, .audio]
        let choices = [("all", word("all"))] + modes.map { ($0.rawValue, workspaceText(language, $0.rawValue)) }
        return WorkbenchSidebarTabs(title: word("filters"), selection: Binding(
            get: { state.modelModality?.rawValue ?? "all" },
            set: { state.modelModality = CreatorMode(rawValue: $0) }
        ), choices: choices, fillsResourceRow: true,
           symbolProvider: { CreatorMode(rawValue: $0)?.symbol ?? "square.grid.2x2" },
           measurementScope: "shared-library-model-filter")
    }
    private func modelCard(_ entry: SharedLibraryBrowserEntry, facts: PickerModelFacts? = nil) -> some View {
        let identity: String? = { if case .operation(_, let id) = entry.selection { return id }; return nil }()
        return SharedModelVariantCard(entry: entry, selected: selectedKeys.contains(entry.id), focused: entryKeyboardFocus == entry.id,
            readiness: readinessName(entry.item.readiness), query: query.text, selectingQuickModel: selectingQuickModel, canvasSidebar: canvasNodeList,
            currentModel: isCurrentChoice(entry), unavailable: pickerReason(entry),
            pickerTitle: useTitle(entry), facts: facts, permitted: isCurrentChoice(entry) && preferredOperation == nil ? [] : modelFunctions(entry),
            expanded: Binding(get: { state.expandedModelFunctions.contains(entry.id) }, set: { if $0 { state.expandedModelFunctions.insert(entry.id) } else { state.expandedModelFunctions.remove(entry.id) } }),
            choose: { selectedKeys = [entry.id]; focusedKey = entry.id; entryKeyboardFocus = entry.id },
            info: { selectedKeys = [entry.id]; focusedKey = entry.id; compactDetailKey = entry.id },
            add: { function in
                dispatchFunction(selectingQuickModel ? .use : .add, entry: entry, function: function)
            }, drag: { function in
                guard let current = SharedModelLibraryCard.resolve(entry, function: function, current: entries), canAdd(current) else { return NSItemProvider() }
                return SharedLibraryBrowserLogic.dragProvider(for: current, controller: insertionController)
            }, insertionIssue: { function in
                guard let current = SharedModelLibraryCard.resolve(entry, function: function, current: entries), SharedLibraryBrowserLogic.allows(selectingQuickModel ? .use : .add, entry: current) else { return word("unavailable", "当前不可用") }
                return selectingQuickModel ? nil : insertionIssue(current)
            }, prepare: { dispatch(.prepare, key: entry.id) },
            prepareTitle: !needsDownload(entry) && SharedLibraryBrowserLogic.allows(.prepare, entry: entry) ? prepareLabel(for: entry) : nil)
            .environment(\.workbenchHoverEnabled, commandScope.permitsModelCardHover)
            .focusable().focused($entryKeyboardFocus, equals: entry.id).focusEffectDisabled()
            .workbenchContextMenu(beforeOpen: { selectForMenu(entry) }) { resourceActions(entry) }
    }

    @ViewBuilder private func programNode(_ entry: SharedLibraryBrowserEntry) -> some View {
        let canInsert = SharedLibraryBrowserLogic.allows(.add, entry: entry)
        let issue = insertionIssue(entry)
        let title = consistencyText(language, "LIB-ENTRY-ADD") + " · " + entry.item.title
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
            HStack(spacing: WorkbenchDesign.Space.segmentGap) {
                Button {
                    if canInsert { dispatch(.add, key: entry.id) }
                    else { focusedKey = entry.id; compactDetailKey = entry.id }
                } label: {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                        Text(entry.item.title).font(sidebarFont(WorkbenchDesign.Font.body, weight: selectedKeys.contains(entry.id) ? .semibold : .regular))
                        Text(entry.item.detail).lineLimit(2).help(entry.item.detail).font(sidebarFont(WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(WorkflowLibraryRowButtonStyle()).disabled(canInsert && issue != nil).help(canInsert ? issue ?? title : CommonText.details.text(language))
                Button {
                    if !selectedKeys.insert(entry.id).inserted { selectedKeys.remove(entry.id) }
                    focusedKey = entry.id; entryKeyboardFocus = entry.id
                } label: { Image(systemName: selectedKeys.contains(entry.id) ? "checkmark.circle.fill" : "circle") }
                    .buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Control.compactSide)).help(word(selectedKeys.contains(entry.id) ? "deselect" : "select"))
                    .accessibilityLabel(word(selectedKeys.contains(entry.id) ? "deselect" : "select"))
                Button { focusedKey = entry.id; compactDetailKey = entry.id } label: { Image(systemName: "info.circle") }
                    .buttonStyle(WorkbenchIconButtonStyle(diameter: WorkbenchDesign.Control.compactSide)).accessibilityLabel(CommonText.details.text(language)).help(CommonText.details.text(language))
            }.padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.block)
                .modifier(WorkflowLibraryRowFeedback(selected: selectedKeys.contains(entry.id), focused: entryKeyboardFocus == entry.id, tracksHover: false))
                .focusable().focused($entryKeyboardFocus, equals: entry.id).focusEffectDisabled()
                .workbenchContextMenu(shape: .block, beforeOpen: { selectForMenu(entry) }) { resourceActions(entry) }
                .workflowLocalDrag { dragProvider(for: entry.id) } preview: { dragPreview(for: entry.id) }
                .accessibilityIdentifier("shared-library-entry-" + entry.id)
            assignedTagButtons(entry)
        }
    }

    private var operationNavigation: some View {
        let root = WorkflowOperationTree.make(visible, models: canvasMode == .nodes, language: language, inventory: pickerInventory)
        var children = root
        var ancestors: [WorkflowOperationTree] = []
        for id in state.operationPath {
            guard let group = children.first(where: { $0.id == id && $0.children != nil }) else { break }
            ancestors.append(group); children = group.children ?? []
        }
        return VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    Button(word("all", "全部")) { state.operationPath = [] }
                        .help(word("back") + " · " + word("all"))
                    ForEach(Array(ancestors.enumerated()), id: \.element.id) { index, item in
                        Image(systemName: "chevron.right").workbenchSheetFont(WorkbenchDesign.Font.caption)
                        Button(item.title) { state.operationPath = Array(ancestors.prefix(index + 1).map(\.id)) }
                            .help(word("back") + " · " + item.title)
                    }
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).padding(.vertical, 3)
            }
            ForEach(children) { item in
                if let entry = item.entry {
                    if canvasNodeList { programNode(entry) } else { entryRow(entry, compact: true) }
                }
                else {
                    Button { state.operationPath = ancestors.map(\.id) + [item.id] } label: {
                        HStack { Text(item.title); Spacer(); Image(systemName: "chevron.right") }
                            .padding(10).frame(maxWidth: .infinity)
                    }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: 0.05))
                }
            }
        }
    }

    private var sidebar: some View {
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                if !scopeDescription.isEmpty {
                    Text(scopeDescription).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        .lineLimit(2).help(scopeDescription).padding(WorkbenchDesign.Space.block)
                }
                if onCollect != nil {
                    collectionScopeButton(collected: true)
                    collectionScopeButton(collected: false)
                } else {
                    scopeButton(word("all", "全部"), icon: "square.grid.2x2", value: .all)
                        .accessibilityHint(word("registered"))
                }
                if canvasMode == nil || canvasMode?.resourceCategory != nil {
                    if canvasMode == nil { sidebarHeading(kindName(.asset)) }
                    ForEach([WorkflowResourceCategory.all, .image, .video, .audio, .text, .data], id: \.self) { type in
                        if canvasMode?.resourceCategory == nil || canvasMode?.resourceCategory == .all || canvasMode?.resourceCategory == type {
                            scopeButton(categoryTitle(type), icon: type.symbol, value: .assets(type))
                        }
                    }
                }
                if canvasMode?.resourceCategory == nil {
                    sidebarHeading(workflowText(language, "library.modelGroup"))
                    ForEach([SharedLibraryItemKind.model, .component, .program, .tool], id: \.self) { kind in
                        if canvasMode == nil || (canvasMode == .nodes && (kind == .model || kind == .component))
                            || (canvasMode == .programs && (kind == .program || kind == .tool)) {
                            scopeButton(kindName(kind), icon: icon(kind), value: .kind(kind))
                        }
                    }
                }
                if !tags.isEmpty { sidebarHeading(word("myTags", "我的标签")) }
                ForEach(tags) { tag in
                    scopeButton(tag.name, icon: "tag", value: .tag(tag.id))
                        .dropDestination(for: String.self) { (keys: [String], _: CGPoint) -> Bool in
                            guard let ids = SharedLibraryBrowserLogic.validatedDropKeys(keys, entries: entries) else { return false }
                            openTagEditor(activityIDs: ids, add: [tag.id]); return true
                        }
                }
                if !folderTree.isEmpty { sidebarHeading(word("folders", "分类")) }
                ForEach(folderTree) { folder in
                    scopeButton(folder.name, icon: "folder", value: .folder(folder.id))
                        .padding(.leading, CGFloat(folderDepth(folder.id)) * WorkbenchDesign.Space.block)
                        .dropDestination(for: WorkflowCanvasTransfer.self) { values, _ in acceptCollectionDrop(values, into: .folder(folder.id)) }
                        .dropDestination(for: String.self) { (keys: [String], _: CGPoint) -> Bool in
                            if onCollect != nil, let owner = insertionController?.assetLibraryOwner {
                                guard let ids = SharedLibraryBrowserLogic.validatedDropKeys(keys, entries: entries) else { return rejectFolderDrop() }
                                let selected = entries.filter { ids.contains($0.id) }
                                let sources = selected.compactMap(\.collectionSource)
                                guard sources.count == selected.count, !sources.isEmpty else { return rejectFolderDrop() }
                                return acceptCollectionDrop([.library(owner: owner, sources: sources)], into: .folder(folder.id))
                            }
                            return acceptDrop(keys) { try store.addMembers($0, to: folder.id) }
                        }
                }
                if !saved.isEmpty { sidebarHeading(word("savedQueries", "智能筛选")).workbenchHelp("MENU-LIBRARY-SAVED") }
                ForEach(saved) { item in
                    scopeButton(item.name, icon: "line.3.horizontal.decrease.circle", value: .saved(item.id))
                        .dropDestination(for: WorkflowCanvasTransfer.self) { values, _ in acceptCollectionDrop(values, into: .saved(item.id)) }.workbenchHelp("MENU-LIBRARY-SAVED-DYNAMIC", target: item.id.uuidString)
                }
            }.padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sidebarHeading(_ title: String) -> some View {
        Text(title).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold).foregroundStyle(.workbenchDetail)
            .padding(.top, WorkbenchDesign.Space.composerSide).padding(.leading, WorkbenchDesign.Space.block)
    }

    private func collectionScopeButton(collected: Bool) -> some View {
        categoryButton(workflowText(language, collected ? "container.library.collected" : "container.library.all"),
                       icon: collected ? "tray.full" : "square.grid.2x2",
                       selected: scope == .all && state.collectedOnly == collected) {
            state.collectedOnly = collected
            selectScope(.all)
        }
    }

    private func scopeButton(_ title: String, icon: String, value: SharedLibraryBrowserScope) -> some View {
        categoryButton(title, icon: icon, selected: scope == value) { selectScope(value) }
    }

    private func categoryButton(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: WorkbenchDesign.Space.block) {
                Image(systemName: icon).frame(width: 16).accessibilityHidden(true)
                Text(title).lineLimit(2).fontWeight(selected ? .semibold : .regular)
            }
            .padding(WorkbenchDesign.Space.block)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? sidebarPalette.ink(WorkbenchDesign.Ink.listSelected) : Color.clear, in: WorkbenchControlShape.block)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
        .help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 12) {
            searchControls
            if (canvasMode == .nodes && scope != .kind(.component)) || (canvasMode == nil && scope == .kind(.model)) {
                WorkbenchScrollView { modelGroups.padding(.bottom, 16) }.scrollPosition(navigationScroll)
            } else if canvasMode == .programs, query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                WorkbenchScrollView { operationNavigation.padding(.bottom, 16) }.scrollPosition(navigationScroll)
            } else if case .failure = visibleResult {
                Spacer()
            } else if visible.isEmpty {
                ContentUnavailableView(word("empty", "没有符合条件的条目"), systemImage: "square.stack")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showsResourceGrid {
                WorkbenchScrollView { resourceGrid.padding(.bottom, 16) }
                    .scrollPosition(navigationScroll).accessibilityIdentifier("shared-library-results")
            } else {
                List(selection: $state.selectedKeys) {
                    ForEach(visible) { entry in
                        entryRow(entry, compact: false).tag(entry.id)
                            .workbenchListRow(selected: selectedKeys.contains(entry.id))
                    }
                }.workbenchListStyle().contentMargins(.bottom, 16, for: .scrollContent).scrollPosition(navigationScroll).accessibilityIdentifier("shared-library-results")
            }
            if !selectingQuickModel { searchFooter.layoutPriority(1) }
        }.padding(.vertical, WorkbenchDesign.Space.block)
    }

    private func tagTarget(_ entry: SharedLibraryBrowserEntry) -> SharedLibraryTagTarget {
        let identity: String
        if case .assetInstance(_, let instance, _) = entry.selection { identity = String(instance.uuidString.prefix(8)) }
        else { identity = entry.id }
        return .init(key: entry.item.key, title: entry.item.title + " · " + identity, legacy: entry.legacyTags, legacyFailure: entry.legacyFailure, activityID: entry.id, contentKind: entry.item.contentKind, inputs: entry.item.inputs, outputs: entry.item.outputs)
    }
    private func openTagEditor(activityIDs: Set<String>, add: Set<UUID> = [], remove: Set<UUID> = []) {
        let selected = SharedLibraryBrowserLogic.tagEditEntries(activityIDs, in: entries)
        tagRequest = .init(targets: selected.map(tagTarget), validations: selected.map(tagValidation), add: add, remove: remove)
    }
    private func categoryTitle(_ type: WorkflowResourceCategory) -> String {
        type == .all ? type.libraryTitle(language) : type.title(language)
    }

    private var scopeTitle: String {
        switch scope {
        case .all: onCollect == nil ? word("all") : workflowText(language, state.collectedOnly ? "container.library.collected" : "container.library.all")
        case .assets(let category): categoryTitle(category)
        case .kind(let value): kindName(value)
        case .tag(let id): word("myTags", "我的标签") + ": " + (store.metadata.tags[id]?.name ?? "—")
        case .folder(let id): word("folders", "分类") + ": " + (store.metadata.folders[id]?.name ?? "—")
        case .saved(let id): word("savedQueries", "智能筛选") + ": " + (store.metadata.savedQueries[id]?.name ?? "—")
        }
    }
    private var filterMenu: some View {
        WorkbenchMenu {
            WorkbenchMenuAction(workflowText(language, "library.filter.advancedConditions")) { showFilters = true }
            WorkbenchMenuAction(workflowText(language, "container.library.tags") + "…", systemImage: "tag") { showTags = true }
            WorkbenchSubmenu(consistencyText(language, "menu.library.saved")) {
                WorkbenchMenuForEach(saved) { item in WorkbenchMenuAction(item.name) { selectScope(.saved(item.id)) } }
            }
            WorkbenchMenuDivider()
            WorkbenchMenuAction(layoutText(language, "saveFilter")) { openSaveQuery() }
                .featureHelp("QUERY-SAVE", language: language)
        } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
            .accessibilityLabel(word("filters")).accessibilityIdentifier("shared-library-filters-menu")
            .help(word("conditions"))
            .workbenchPopover(isPresented: $showFilters, title: workflowText(language, "childPanel.name.filters"), arrowEdge: .bottom) { filterPopover }
            .workbenchPopover(isPresented: $showTags, title: workflowText(language, "childPanel.name.tags"), arrowEdge: .bottom) { queryTagPopover }
    }

    private var searchMore: some View {
        WorkbenchMenu {
            if !headerOnly && !compact {
                if !selectingQuickModel && !validSelection.isEmpty {
                    WorkbenchMenuText(selectionCount)
                    bulkActions
                    WorkbenchMenuDivider()
                }
                if showsResourceGrid {
                    WorkbenchSubmenu(word("thumbnailSize")) {
                        WorkbenchMenuOptions(word("thumbnailSize"), selection: $state.thumbnailSize, choices: [(150.0, "S"), (190.0, "M"), (240.0, "L")])
                    }
                }
                if onCollect != nil {
                    WorkbenchSubmenu(workflowText(language, "container.sort.title")) {
                        WorkbenchMenuForEach(SharedLibraryAssetSort.allCases, id: \.self) { order in
                            WorkbenchMenuAction(workflowText(language, "container.sort." + order.rawValue), checked: state.assetSort == order) { state.assetSort = order }
                        }
                    }
                }
                WorkbenchMenuDivider()
            }
            if allowsImport {
                WorkbenchMenuAction(layoutText(language, "importAsset"), action: onImport)
                    .help(layoutText(language, "importAsset") + " · " + importTargetDescription)
                WorkbenchMenuDivider()
            }
            WorkbenchMenuAction(consistencyText(language, "menu.library.manage")) { showOrganizer = true }
                .featureHelp("MENU-LIBRARY-MANAGE", language: language)
            WorkbenchMenuDivider()
            WorkbenchMenuAction(word("undo")) { perform { try store.undo() } }.disabled(!store.canUndo)
                .featureHelp("MENU-LIBRARY-UNDO", language: language)
            WorkbenchMenuAction(word("redo")) { perform { try store.redo() } }.disabled(!store.canRedo)
                .featureHelp("MENU-LIBRARY-REDO", language: language)
            if onCollect != nil, let controller = insertionController, let owner = controller.assetLibraryOwner {
                WorkbenchMenuDivider()
                WorkbenchMenuAction(workflowText(language, "container.library.undoCollection")) {
                    updateCollectionHistory(controller, owner: owner, redo: false)
                }.disabled(!controller.canUndoCollection)
                WorkbenchMenuAction(workflowText(language, "container.library.redoCollection")) {
                    updateCollectionHistory(controller, owner: owner, redo: true)
                }.disabled(!controller.canRedoCollection)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(minWidth: headerOnly ? WorkbenchDesign.Height.control : nil, minHeight: headerOnly ? WorkbenchDesign.Height.control : nil)
        }
        .help(word("more")).accessibilityLabel(word("more")).accessibilityIdentifier("shared-library-more")
    }
    private var browserSearchField: some View {
        HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
            Button { submitSearch() } label: { Image(systemName: "magnifyingglass").padding(4) }
                .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).accessibilityLabel(word("searchNow", "搜索"))
            LibrarySearchField(text: searchTextBinding)
                .textFieldStyle(.plain).focused($searchFocused).onSubmit { submitSearch() }
                .accessibilityIdentifier("shared-library-search")
                .workbenchHelp("LIB-SEARCH", tooltip: word("search", "搜索名称、说明或我的标签"))
        }
        .padding(.horizontal, WorkbenchDesign.Space.captionInset)
        .padding(.vertical, canvasNodeList ? 0 : WorkbenchDesign.Space.captionInset)
        .workbenchInputSurface()
    }

    private var searchBar: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            if !compact && !selectingQuickModel {
                Text(scopeTitle).font(.headline).lineLimit(1).help(scopeTitle)
                Spacer(minLength: 0)
            }
            browserSearchField
            if !canvasNodeList {
                filterMenu
                if !compact || onCollect == nil { searchMore }
            }
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap) {
            searchBar
            if canvasNodeList {
                HStack(spacing: WorkbenchDesign.Space.segmentGap) {
                    filterMenu
                    if onCollect == nil { searchMore }
                    Spacer(minLength: 0)
                    nodeLibraryActions
                }
            }
            if state.hasUnsubmittedText {
                Text(word("searchPending", "待搜索 · 当前仍显示上次搜索结果")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }

            if compact && !selectingQuickModel { compactScopeControls }
            if hasSearchTokens || query.scope != nil || query.properties?.isEmpty == false || query.textTagCombination == .any {
                activeFilters
            }
        }
    }

    private var compactScopeControls: some View {
        HStack {
            WorkbenchMenu(scope != .all && !(onCollect != nil && state.collectedOnly) ? workflowText(language, "baseline02.library.folders") : (onCollect != nil ? workflowText(language, state.collectedOnly ? "container.library.collected" : "container.library.all") : scopeTitle)) {
                if onCollect != nil {
                    WorkbenchMenuAction(CommonText.savedToProjectAssetLibrary.text(language)) { state.collectedOnly = true; selectScope(.all) }
                    WorkbenchMenuAction(workflowText(language, "container.library.all")) { state.collectedOnly = false; selectScope(.all) }
                } else { WorkbenchMenuAction(word("all", "全部")) { selectScope(.all) } }
                if canvasMode == nil || canvasMode?.resourceCategory == .all {
                    WorkbenchMenuForEach(WorkflowResourceCategory.libraryOrder, id: \.self) { type in
                        WorkbenchMenuAction(type.libraryTitle(language)) { selectScope(.assets(type)) }
                    }
                }
                if canvasMode == nil || canvasMode == .nodes {
                    WorkbenchMenuForEach([SharedLibraryItemKind.model, .component], id: \.self) { kind in
                        WorkbenchMenuAction(kindName(kind)) { selectScope(.kind(kind)) }
                    }
                }
                if canvasMode == nil || canvasMode == .programs {
                    WorkbenchMenuForEach([SharedLibraryItemKind.program, .tool], id: \.self) { kind in
                        WorkbenchMenuAction(kindName(kind)) { selectScope(.kind(kind)) }
                    }
                }
                WorkbenchMenuForEach(folders) { folder in WorkbenchMenuAction(folder.name) { selectScope(.folder(folder.id)) } }
                WorkbenchMenuForEach(saved) { saved in WorkbenchMenuAction(saved.name) { selectScope(.saved(saved.id)) } }
            }.workbenchSheetFont(WorkbenchDesign.Font.caption)
            Spacer(minLength: 0)
            if onCollect != nil {
                WorkbenchMenu {
                    WorkbenchMenuForEach(SharedLibraryAssetSort.allCases, id: \.self) { order in
                        WorkbenchMenuAction(workflowText(language, "container.sort." + order.rawValue)) { state.assetSort = order }
                    }
                } label: { Image(systemName: "arrow.up.arrow.down").padding(6) }
                    .accessibilityLabel(workflowText(language, "container.sort.title"))
                    .help(workflowText(language, "container.sort." + state.assetSort.rawValue))
            }
        }
    }

    private var activeFilters: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap) {
            if query.scope != nil || query.properties?.isEmpty == false {
                WorkbenchScrollView {
                    SharedLibraryPropertySummary(query: Binding(get: { query }, set: { query = $0 }), items: entries.map(\.item),
                        context: queryContext, store: store, fixedScopeDescription: scopeTitle, showsFixedScope: scope == .all)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: CGFloat(displayPreferences.textPointSize) * 5)
            }
            if query.textTagCombination == .any { Text(word("logicAnyBadge", "文字或标签任一符合")).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold).foregroundStyle(.tint) }
            if hasSearchTokens {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        if compact && scope != .all { token(scopeTitle) { selectScope(.all) } }
                        if !query.text.isEmpty { token(query.text) { query.text = "" } }
                        ForEach(WorkflowResultQueryState.tagConditions(query.allTagIDs, store: store, missingLabel: metadataText(language, "deletedTagCondition")), id: \.id) { tag in token(word("allTags", "同时包含标签") + ": " + state.tagPresentation.title(tag.id, tags: store.metadata.tags, missing: metadataText(language, "deletedTagCondition"))) { query.allTagIDs.remove(tag.id) } }
                        ForEach(WorkflowResultQueryState.tagConditions(query.anyTagIDs, store: store, missingLabel: metadataText(language, "deletedTagCondition")), id: \.id) { tag in token(word("anyTags", "至少一个标签") + ": " + state.tagPresentation.title(tag.id, tags: store.metadata.tags, missing: metadataText(language, "deletedTagCondition"))) { query.anyTagIDs.remove(tag.id) } }
                        dimensionTokens(query.kinds, path: \.kinds, label: kindName)
                        dimensionTokens(query.roles, path: \.roles, label: { SharedLibraryRolePresentation.label($0, language: language) })
                        dimensionTokens(query.inputs, path: \.inputs, label: { word("inputs", "输入能力") + ": " + dataName($0) })
                        dimensionTokens(query.outputs, path: \.outputs, label: { word("outputs", "输出能力") + ": " + dataName($0) })
                        dimensionTokens(query.contentKinds, path: \.contentKinds, label: dataName)
                        dimensionTokens(query.readiness, path: \.readiness, label: readinessName)
                        dimensionTokens(query.compatibility, path: \.compatibility, label: compatibilityName)
                        factTokens(\.concepts); factTokens(\.producers); factTokens(\.consumers); factTokens(\.formats)
                    }
                }
            }
            if !query.allTagIDs.union(query.anyTagIDs).filter({ store.metadata.tags[$0] == nil }).isEmpty {
                WorkflowTechnicalDetails(value: query.allTagIDs.union(query.anyTagIDs).filter { store.metadata.tags[$0] == nil }.sorted { $0.uuidString < $1.uuidString }.map { state.tagPresentation.title($0, tags: store.metadata.tags, missing: metadataText(language, "deletedTagCondition")) + ": " + $0.uuidString }.joined(separator: "\n"))
            }
        }
    }
    private var searchFooter: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            switch visibleResult {
            case .failure:
                Text(metadataText(language, "countUnavailable"))
            case .success(let matches):
                let total = eligibleEntries.count
                let hidden = total - matches.count
                if hidden > 0 {
                    Text(workflowText(language, "close04.library.hiddenByFilters", arguments: ["count": String(hidden)]))
                        .fixedSize(horizontal: false, vertical: true)
                    Button(workflowText(language, "close04.library.showAll"), action: showAll)
                        .accessibilityIdentifier("shared-library-show-all")
                } else if total > 0 {
                    Text(workflowText(language, "library.filter.matchCount",
                        arguments: ["count": String(matches.count), "total": String(total)]))
                }
            }
            Spacer(minLength: 0)
            WorkbenchFeatureGuideButton(store: featureHelp)
        }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
    }

    private func showAll() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        // Clear only browser filters. The caller still owns the available entries and workflow context.
        let pendingText = state.hasUnsubmittedText ? state.draftText : nil
        selectScope(.all)
        state.setDraftQuery(.init())
        if let pendingText { state.draftText = pendingText }
        if onCollect != nil { state.collectedOnly = false }
        if !selectingQuickModel { state.modelModality = nil }
    }

    private var hasSearchTokens: Bool {
        query.facts?.isEmpty == false || (compact && scope != .all) || !query.text.isEmpty || !query.allTagIDs.isEmpty || !query.anyTagIDs.isEmpty
            || !query.kinds.isEmpty || !query.roles.isEmpty || !query.inputs.isEmpty || !query.outputs.isEmpty
            || !query.contentKinds.isEmpty || !query.readiness.isEmpty || !query.compatibility.isEmpty
    }
    private func countAddingTag(_ id: UUID) -> Int {
        var value = query; value.allTagIDs.insert(id)
        return Set(((try? SharedLibraryBrowserLogic.visibleEntries(entries, store: store, query: value, scope: scope, context: queryContext)) ?? []).map(\.item.key)).count
    }
    private func token(_ title: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) { HStack(spacing: 3) { Text(title); Image(systemName: "xmark") }.padding(4) }
            .buttonStyle(WorkbenchGlassButtonStyle()).workbenchSheetFont(WorkbenchDesign.Font.caption).help(word("removeCondition", "仅移除检索条件，不改变对象标签"))
    }
    private func dimensionTokens<T: Hashable>(_ values: Set<T>, path: WritableKeyPath<SharedLibraryQuery, Set<T>>, label: @escaping (T) -> String) -> some View {
        ForEach(Array(values).sorted { label($0) < label($1) }, id: \.self) { value in token(label(value)) { query[keyPath: path].remove(value) } }
    }

    private func updateCollectionHistory(_ controller: WorkflowController, owner: WorkflowAssetLibraryOwner, redo: Bool) {
        Task {
            do {
                guard insertionController === controller, controller.assetLibraryOwner == owner,
                      controller.canEditLibraryMetadata else { throw SharedLibraryError.staleAnnotation }
                if redo { try await controller.redoCollection() } else { try await controller.undoCollection() }
            } catch { errorMessage = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
    }
    private func editFolderMembership(_ values: [SharedLibraryBrowserEntry], validations: [() throws -> Void], folder: UUID, adding: Bool) {
        perform {
            let keys = try SharedLibraryBrowserLogic.validatedOrganizationKeys(values, validations: validations)
            if adding { try store.addMembers(keys, to: folder) } else { try store.removeMembers(keys, from: folder) }
        }
    }

    private var selectionCount: String { word("selected", "已选") + " \(validSelection.count)" }

    private var bulkControls: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            Text(selectionCount).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            Spacer(minLength: 0)
            WorkbenchMenu(word("more")) { bulkActions } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel(word("more"))
                .help(word("more"))
        }
    }

    @WorkbenchMenuBuilder private var bulkActions: WorkbenchMenuRows {
        let capturedSelection = validSelection
        let capturedEntries = selectedMetadataEntries
        let capturedKeys = Set(capturedEntries.map { $0.item.key })
        let validations = capturedEntries.map(tagValidation)
        let stillSelected = { validSelection == capturedSelection && selectedMetadataKeys == capturedKeys }
        WorkbenchSubmenu(word("bulkTags", "批量标签"), systemImage: "tag") {
            WorkbenchMenuAction(CommonText.editTags.text(language)) { openTagEditor(activityIDs: capturedSelection) }
            WorkbenchMenuForEach(tags) { tag in
                WorkbenchMenuAction(word("addTag", "添加标签") + " · " + tag.name + "…") {
                    openTagEditor(activityIDs: capturedSelection, add: [tag.id])
                }
                WorkbenchMenuAction(word("removeTag", "移除标签") + " · " + tag.name + "…") {
                    openTagEditor(activityIDs: capturedSelection, remove: [tag.id])
                }
            }
            if tags.isEmpty { WorkbenchMenuText(word("noTags", "尚无我的标签")) }
        }.disabled(selectedTagKeys.isEmpty).validation(stillSelected)
        WorkbenchSubmenu(word("bulkFolders", "批量分类"), systemImage: "folder") {
            WorkbenchMenuForEach(folders) { folder in
                WorkbenchMenuAction(word("addToFolder", "加入分类") + " · " + folder.name) {
                    editFolderMembership(capturedEntries, validations: validations, folder: folder.id, adding: true)
                }
                WorkbenchMenuAction(word("removeFromFolder", "移出分类") + " · " + folder.name) {
                    editFolderMembership(capturedEntries, validations: validations, folder: folder.id, adding: false)
                }
            }
            if folders.isEmpty { WorkbenchMenuText(word("noFolders", "尚无分类")) }
        }.disabled(selectedMetadataKeys.isEmpty).validation(stillSelected)
    }

    private func assetSummary(_ entry: SharedLibraryBrowserEntry) -> some View {
        let type = WorkflowResourceCategory.libraryKind(entry.item.contentKind)
        let metadata = entry.metadataSnapshot?.asset.metadata
        return HStack(spacing: 5) {
            Label(type == .data ? type.libraryTitle(language) : type.title(language), systemImage: type.symbol)
            if type == .image, let width = metadata?.width ?? entry.item.assetFacts?.width, let height = metadata?.height ?? entry.item.assetFacts?.height {
                Text(verbatim: "\(width) × \(height)")
            } else if let audio = metadata?.audio?.format, audio.sampleRate > 0 {
                Text(WorkbenchDisplayFormat.seconds(Double(audio.frameCount) / audio.sampleRate, decimals: 1, language: language))
            } else if let video = metadata?.video, video.durationDenominator > 0 {
                Text(WorkbenchDisplayFormat.seconds(Double(video.durationNumerator) / Double(video.durationDenominator), decimals: 1, language: language))
            }
        }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func entryRow(_ entry: SharedLibraryBrowserEntry, compact: Bool) -> some View {
        let addIssue = insertionIssue(entry)
        let content = HStack(alignment: .top, spacing: 7) {
            if entry.item.kind == .asset, let readPreview, entry.item.contentKind == .image || entry.item.contentKind == .video {
                WorkflowLibraryPreview(entry: entry, cache: state.previewCache, pixels: 160, load: { try await readPreview(entry) })
                    .frame(width: 84, height: 62)
            } else if entry.item.kind != .asset {
                Image(systemName: icon(entry.item.kind)).foregroundStyle(.workbenchDetail)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.item.title).font(.callout.weight(selectedKeys.contains(entry.id) ? .semibold : .medium)).lineLimit(2).help(entry.item.title)
                if entry.item.kind == .asset { assetSummary(entry) }
                if entry.item.kind == .asset, entry.item.contentKind == .text, let readPreview {
                    WorkflowLibraryPreview(entry: entry, cache: state.previewCache, pixels: 160, load: { try await readPreview(entry) }).fixedSize(horizontal: false, vertical: true)
                } else { Text(entry.item.detail).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).lineLimit(2).help(entry.item.detail) }
                if entry.item.kind == .model {
                    ModelSpecificationSummary(descriptor: ModelNodeCatalog.entries.first { $0.id == entry.item.key })
                    if case .operation(let id, _) = entry.selection, let definition = WorkflowRegistry.standard.operation(id)?.definition {
                        Text(WorkflowCanvasPresentation.operationDetail(definition, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(2)
                    }
                    Text(entry.item.inputs.map(dataName).sorted().joined(separator: "/") + " → " + entry.item.outputs.map(dataName).sorted().joined(separator: "/"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(2)
                }
                if !(store.metadata.tagAssignments[entry.item.key] ?? []).isEmpty {
                    Text(assignedTagNames(entry.item.key)).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(2).help(assignedTagNames(entry.item.key))
                }
                if !entry.legacyTags.isEmpty && !store.metadata.importedLegacyKeys.contains(entry.item.key) {
                    Text(word("legacy", "有尚未整合的旧标签")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if let footer = SharedLibraryBrowserLogic.rowFooter(entry.item,
                    readiness: readinessName(entry.item.readiness), kind: kindName(entry.item.kind)) {
                    Text(footer).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if let reason = addIssue {
                    Text(reason).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if compact {
                if canPreview(entry), canvasMode?.resourceCategory != nil {
                    Button { dispatch(.preview,key:entry.id) } label: { Image(systemName:"arrow.up.right.square") }
                        .buttonStyle(WorkbenchGlassButtonStyle(compact:true))
                        .accessibilityLabel(word("preview","预览"))
                }
                Button {
                    if selectedKeys.contains(entry.id) { selectedKeys.remove(entry.id) }
                    else { selectedKeys.insert(entry.id) }
                    focusedKey = entry.id
                    entryKeyboardFocus = entry.id
                } label: {
                    Image(systemName: selectedKeys.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                }
                .buttonStyle(WorkbenchGlassButtonStyle(compact: true))
                .accessibilityLabel(selectedKeys.contains(entry.id)
                    ? word("deselect", "取消选择") : word("select", "选择"))
                if !selectingQuickModel, SharedLibraryBrowserLogic.allows(.add, entry: entry) {
                    Button { dispatch(.add,key:entry.id) } label: { Image(systemName:"plus.circle") }
                        .buttonStyle(WorkbenchGlassButtonStyle(compact:true))
                        .accessibilityLabel(consistencyText(language, "LIB-ENTRY-ADD"))
                        .disabled(addIssue != nil).help(addIssue ?? consistencyText(language, "LIB-ENTRY-ADD"))
                }
                Button { compactDetailKey=entry.id } label: { Image(systemName:"info.circle") }
                    .buttonStyle(WorkbenchGlassButtonStyle(compact:true))
                    .accessibilityLabel(CommonText.details.text(language))
            }
        }
        .padding(6)
        let row = Group {
            if compact {
                content.modifier(WorkbenchItemFeedback(selected: selectedKeys.contains(entry.id), focused: entryKeyboardFocus == entry.id, shape: .block))
            } else {
                // The List paints selection and hover across the entry and its tag buttons.
                content.modifier(WorkflowLibraryRowFeedback(selected: false, focused: entryKeyboardFocus == entry.id, tracksHover: false))
            }
        }
        .onTapGesture {
            focusedKey = entry.id
            if compact { entryKeyboardFocus = entry.id }
            if compact { selectedKeys = [entry.id]; if canvasMode?.resourceCategory == nil { compactDetailKey = entry.id } }
        }
        .accessibilityIdentifier("shared-library-entry-" + entry.id)
        VStack(alignment: .leading, spacing: 4) {
            row.workbenchContextMenu(shape: .block, beforeOpen: { selectForMenu(entry) }) { resourceActions(entry) }.workflowLocalDrag { dragProvider(for: entry.id) } preview: { dragPreview(for: entry.id) }
                .onTapGesture(count:2) { if entry.item.kind == .asset,canPreview(entry) { dispatch(.preview,key:entry.id) } }
                .focusable().focused($entryKeyboardFocus, equals: entry.id).focusEffectDisabled()
                .onKeyPress(.space) { guard entry.item.kind == .asset,canPreview(entry) else { return .ignored }; dispatch(.preview,key:entry.id);return .handled }
            assignedTagButtons(entry)
        }
    }

    @ViewBuilder private func assignedTagButtons(_ entry: SharedLibraryBrowserEntry) -> some View {
        if let ids = store.metadata.tagAssignments[entry.item.key], !ids.isEmpty {
                HStack {
                    ForEach(tags.filter { ids.contains($0.id) }) { tag in
                        Button(tag.name) { query.allTagIDs.insert(tag.id) }.buttonStyle(WorkbenchGlassButtonStyle(compact: true))
                            .help(metadataText(language, "tagFiltersOnly"))
                    }
                }.workbenchSheetFont(WorkbenchDesign.Font.caption).padding(.horizontal, 6)
        }
    }

    private func selectForMenu(_ entry: SharedLibraryBrowserEntry) {
        guard contentVisible, visible.contains(where: { $0.id == entry.id && $0.selection == entry.selection }) else { return }
        if !selectedKeys.contains(entry.id) { selectedKeys = [entry.id] }
        focusedKey = entry.id
        entryKeyboardFocus = entry.id
    }

    private func resourceActions(_ entry: SharedLibraryBrowserEntry) -> WorkbenchMenuRows {
        let owner = insertionController?.assetLibraryOwner
        return resourceMenuRows(entry).validation {
            contentVisible && insertionController?.assetLibraryOwner == owner && entries.contains {
                $0.id == entry.id && $0.selection == entry.selection && $0.metadataSnapshot == entry.metadataSnapshot && $0.collected == entry.collected
            }
        }
    }

    @WorkbenchMenuBuilder private func resourceMenuRows(_ entry: SharedLibraryBrowserEntry) -> WorkbenchMenuRows {
        if canPreview(entry) { WorkbenchMenuAction(word("viewReadOnly") + "…") { dispatch(.preview, key: entry.id) } }
        WorkbenchMenuAction(word("detailsAndTags")) { focusedKey = entry.id; compactDetailKey = compact ? entry.id : nil }
        if SharedLibraryBrowserLogic.allows(.location, entry: entry) {
            WorkbenchMenuAction(word("location")) { dispatch(.location, key: entry.id) }
        }
        if entry.item.kind == .asset {
            WorkbenchMenuDivider()
            WorkbenchMenuAction(CommonText.editTags.text(language)) { openTagEditor(activityIDs: [entry.id]) }
                .disabled(SharedLibraryBrowserLogic.tagEditEntries([entry.id], in: [entry]).isEmpty)
        }
        WorkbenchMenuDivider()
        if !selectingQuickModel, SharedModelLibraryCard.functions(entry).count <= 1, SharedLibraryBrowserLogic.allows(.add, entry: entry) {
            WorkbenchMenuAction(consistencyText(language, "LIB-ENTRY-ADD")) { dispatch(.add, key: entry.id) }.disabled(!canAdd(entry))
        }
        if entry.item.kind == .asset, entry.runtimeValue == nil || entry.runtimeValue?.reference != nil, let onExternalCopy {
            WorkbenchMenuAction(word("openExternalCopy")) {
                guard let current = SharedLibraryBrowserLogic.currentEntry(key: entry.id, entries: entries, action: .preview), current.selection == entry.selection else { return }
                onExternalCopy(current)
            }
        }
        if let onCollect, entry.item.kind == .asset, !entry.collected {
            WorkbenchMenuAction(CommonText.saveToProjectAssetLibrary.text(language), id: "asset.collection") { onCollect([entry], true) }
        }
        if let export = exportCommand(for: entry, requireSingleSelection: false) {
            WorkbenchMenuAction(CommonText.export.text(language), action: export.action)
        }
        if let onCollect, entry.item.kind == .asset, entry.collected {
            WorkbenchMenuDivider()
            WorkbenchMenuAction(CommonText.removeFromProjectAssetLibrary.text(language), role: .destructive, id: "asset.collection") { onCollect([entry], false) }
        }
    }
    @ViewBuilder private func generationSource(_ entry: SharedLibraryBrowserEntry) -> some View {
        // An unversioned asset can merge occurrences of different versions.
        if entry.runtimeValue != nil || entry.metadataSnapshot?.record != nil,
           let controller = insertionController, controller.canReadLibraryMetadata,
           let facts = entry.item.assetFacts, controller.projectID == facts.projectID, controller.projectInstanceID == facts.instanceID,
           let occurrences = facts.occurrences, !occurrences.isEmpty {
            let step = entry.metadataSnapshot?.record?.stepID
            let ids = Set(occurrences.filter { step == nil || $0.stepID == step }.map(\.runID))
            ForEach(controller.runs.filter { ids.contains($0.id) }, id: \.id) { run in
                detailLine(metadataText(language, "source"), WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: language))
            }
        }
        if let snapshot = entry.metadataSnapshot {
            if let job = snapshot.job {
                detailLine(metadataText(language, "source"), job.createdAt.formatted(date: .abbreviated, time: .standard))
            } else if let record = snapshot.record, let definition = WorkflowRegistry.standard.operation(record.operationID)?.definition {
                detailLine(metadataText(language, "source"), WorkflowCanvasPresentation.operationTitle(definition, language: language))
            }
        }
    }

    private func details(_ entry: SharedLibraryBrowserEntry, showsName: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !visible.contains(where: { $0.id == entry.id }) {
                Text(metadataText(language, "filteredSelection")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.orange)
            }
            if entry.item.kind == .asset, canPreview(entry), let readPreview {
                WorkflowLibraryPreview(entry: entry, cache: state.previewCache, pixels: Int(state.thumbnailSize * 2), load: { try await readPreview(entry) })
                    .frame(maxWidth: .infinity)
                    .aspectRatio(1.6, contentMode: .fit)
            }
            if showsName { Text(entry.item.title).font(.headline).textSelection(.enabled) }
            if entry.item.kind == .asset {
                assetSummary(entry)
                generationSource(entry)
            }
            Text(entry.item.detail).font(.callout).foregroundStyle(.workbenchDetail).textSelection(.enabled)
            let functions = entry.item.kind == .model ? modelFunctions(entry) : []
            if functions.count > 1 && !pickerViewOnly(entry) {
                ForEach(functions, id: \.id) { function in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(WorkflowCanvasPresentation.operationTitle(function, language: language))
                        WorkbenchActionRow(useTitle(entry), icon: "checkmark.circle", opens: false) { dispatchFunction(.use, entry: entry, function: function.id) }
                            .disabled(!canUse(entry))
                        if !selectingQuickModel {
                            WorkbenchActionRow(consistencyText(language, "LIB-ENTRY-ADD"), icon: "plus", opens: false) { dispatchFunction(.add, entry: entry, function: function.id) }
                                .disabled(SharedModelLibraryCard.resolve(entry, function: function.id, current: entries).map { !canAdd($0) } ?? true)
                        }
                    }
                }
            }
            if functions.count <= 1, canUse(entry) {
                WorkbenchActionRow(useTitle(entry), icon: "checkmark.circle", opens: false) { dispatch(.use, key: entry.id) }
                    .accessibilityIdentifier("shared-library-use")
                if entry.item.readiness != .available {
                    Text(workflowText(language, "baseline02.library.draftOnly"))
                        .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
            }
            primaryDetailActions(entry, functions: functions.count)
            if !selectingQuickModel, let reason = insertionIssue(entry) { Text(reason).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
            if case .runtime(let source) = entry.collectionSource, let navigation = containerNavigation {
                WorkbenchActionRow(CommonText.showSourceOnCanvas.text(language), icon: "scope", opens: false) { navigation.source(source.call) }
                    .accessibilityIdentifier("shared-library-locate-source")
            }
            WorkbenchMenu(word("more")) { resourceActions(entry) } label: { Label(word("more"), systemImage: "ellipsis") }
                .accessibilityIdentifier("shared-library-detail-actions-" + entry.id)
            if !pickerViewOnly(entry), !needsDownload(entry), SharedLibraryBrowserLogic.allows(.prepare, entry: entry) {
                WorkbenchActionRow(prepareLabel(for: entry) + "…", icon: "arrow.down.circle") { dispatch(.prepare, key: entry.id) }
                    .accessibilityIdentifier("shared-library-prepare")
            }
            DisclosureGroup(CommonText.technicalInformation.text(language)) {
                technicalFields(entry)
            }
            if let snapshot = entry.metadataSnapshot {
                SharedAssetMetadataPanel(snapshot: snapshot, library: store, validate: tagValidation(entry), save: annotationSave(entry),
                    showsName: snapshot.asset.name != entry.item.title,
                    onQuery: { properties in
                        var next = query; next.properties = SharedLibraryPropertyQuery.merging(next.properties, properties)
                        state.setDraftQuery(next)
                    }, onOpenSource: { reference in
                        let matches = entries.filter { $0.metadataSnapshot?.record?.reference == reference }
                        let sameInstance = matches.filter { $0.metadataSnapshot?.instanceID == snapshot.instanceID }
                        if let target = sameInstance.first ?? (matches.count == 1 ? matches.first : nil) {
                            focusedKey = target.id; compactDetailKey = compact ? target.id : nil
                        } else { errorMessage = WorkflowIssue("sourceMissing", code: "metadata.panel.sourceMissing") }
                    })
            } else if let runtime = entry.runtimeValue, let identity = runtime.annotationIdentity {
                RuntimeValueMetadataPanel(value: runtime, identity: identity, title: entry.item.title, library: store, validate: tagValidation(entry), showsName: false)
            } else if entry.runtimeValue == nil {
                SharedLibraryTagSection(store: store, target: tagTarget(entry), validateTarget: tagValidation(entry))
            }
            if case .unavailable(let reason) = entry.selection {
                Text(reason).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).textSelection(.enabled)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func technicalFields(_ entry: SharedLibraryBrowserEntry) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            Text(word("legend", "能力 / 我的标签")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            detailLine(word("kind", "类别"), kindName(entry.item.kind))
            let asset = entry.item.kind == .asset
            if !asset || entry.item.readiness != .unknown {
                detailLine(word("readiness", "就绪状态"), pickerReason(entry) ?? readinessName(entry.item.readiness))
            }
            if !asset || entry.item.compatible != nil {
                detailLine(word("compatibility", "兼容性"), compatibilityName(entry.item.compatible))
            }
            if !entry.item.role.isEmpty { detailLine(word("role", "用途"), SharedLibraryRolePresentation.label(entry.item.role, language: language)) }
            if !asset || !entry.item.inputs.isEmpty {
                detailLine(word("inputs", "输入能力"), kindList(entry.item.inputs))
            }
            if !asset || !entry.item.outputs.isEmpty {
                detailLine(word("outputs", "输出能力"), kindList(entry.item.outputs))
            }
            if let kind = entry.item.contentKind { detailLine(word("content", "内容类型"), dataName(kind)) }
            if !entry.facts.isEmpty {
                WorkflowTechnicalDetails(value: entry.facts.joined(separator: "\n") + "\n" + entry.item.key)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func primaryDetailActions(_ entry: SharedLibraryBrowserEntry, functions: Int) -> some View {
        if !selectingQuickModel, functions <= 1, SharedLibraryBrowserLogic.allows(.add, entry: entry) {
            Button { dispatch(.add, key: entry.id) } label: {
                Text(consistencyText(language, "LIB-ENTRY-ADD")).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity).padding(.vertical, WorkbenchDesign.Space.block)
            }.buttonStyle(WorkbenchPrimaryButtonStyle())
                .accessibilityIdentifier("shared-library-add")
                .workbenchHelp("LIB-ENTRY-ADD", target: "entry:\(entry.id):\(entry.selection):\(entry.metadataSnapshot?.instanceID)")
                .disabled(!canAdd(entry))
        }
        if canPreview(entry) {
            WorkbenchActionRow(word("preview", "预览") + "…", icon: "eye") { dispatch(.preview, key: entry.id) }
                .accessibilityIdentifier("shared-library-preview")
                .workbenchHelp("LIB-ENTRY-INFO", target: "entry:\(entry.id):\(entry.selection):\(entry.metadataSnapshot?.instanceID)")
        }
    }

    private func detailLine(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).workbenchSheetFont(WorkbenchDesign.Font.caption, weight: .semibold)
            Text(value).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
        }
    }

    private func assignedTagNames(_ key: String) -> String {
        let assigned = store.metadata.tagAssignments[key] ?? []
        let names = tags.filter { assigned.contains($0.id) }.map(\.name).joined(separator: " · ")
        return names.isEmpty ? word("none", "无") : names
    }

    private var filterToken: String {
        String(describing: ObjectIdentifier(state)) + String(describing: ObjectIdentifier(store)) + String(describing: scope)
            + String(describing: queryContext.projectID) + String(describing: queryContext.instanceID)
    }
    private var filterPopover: some View {
        SharedLibraryFilterEditor(query: query, token: filterToken, store: store, items: entries.map(\.item), context: queryContext, scopeTitle: scopeTitle,
            current: { (query, filterToken) }, apply: { query = $0 }, close: { showFilters = false })
    }
    private func openSaveQuery() {
        guard workflowContext == nil else {
            errorMessage = WorkflowIssue("relatedSaveScope", code: "metadata.panel.workspace.relatedSaveScope")
            return
        }
        do {
            let captured = try SharedLibraryBrowserLogic.queryForSaving(query, scope: scope, store: store)
            saveQueryRequest = .init(query: captured, scopeTitle: scopeTitle, tagTitles: Dictionary(uniqueKeysWithValues: captured.allTagIDs.union(captured.anyTagIDs).map { ($0, state.tagPresentation.title($0, tags: store.metadata.tags, missing: metadataText(language, "deletedTagCondition"))) }))
        } catch { errorMessage = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }

    private func filterGroup<Value: Hashable>(
        _ title: String, values: [Value],
        keyPath: WritableKeyPath<SharedLibraryQuery, Set<Value>>,
        label: @escaping (Value) -> String
    ) -> some View {
        WorkbenchMenu(title + " (\(query[keyPath: keyPath].count))") {
            WorkbenchMenuForEach(values, id: \.self) { value in
                WorkbenchMenuToggle(label(value), isOn: setBinding(keyPath, value))
            }
        }
    }

    private func submitSearch() {
        let composing = (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
        state.submitSearch(hasMarkedText: composing)
    }

    private var queryTagPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField(word("tagSearch", "搜索或新建标签"), text: $tagSearch)
                Button(workflowText(language, "library.tag.new")) {
                    perform {
                        let id = try store.createTags([tagSearch]).first!
                        query.allTagIDs.insert(id); tagSearch = ""
                    }
                }.disabled(tagSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(word("systemTags", "预置条件")).font(.headline)
                    if canvasMode?.resourceCategory != nil || scope == .kind(.asset) || canvasMode == nil {
                        contentConditionGroup(word("content", "素材内容"), path: \.contentKinds)
                        factConditions(word("concept", "内容用途"), path: \.concepts)
                        factConditions(word("producer", "生产方"), path: \.producers)
                        factConditions(word("consumer", "候选接收方 · 结构另验"), path: \.consumers)
                        factConditions(word("format", "实际格式"), path: \.formats)
                    }
                    if canvasMode?.resourceCategory == nil && scope != .kind(.asset) {
                        contentConditionGroup(word("inputs", "可接收"), path: \.inputs)
                        contentConditionGroup(word("outputs", "可输出"), path: \.outputs)
                        factConditions(word("model", "模型 / 实现"), path: \.producers)
                    }
                    Text(word("myTags", "我的标签")).font(.headline).padding(.top, WorkbenchDesign.Space.block)
                    ForEach(tags.filter { tagSearch.isEmpty || $0.name.localizedStandardContains(tagSearch) }) { tag in
                        Toggle(tag.name, isOn: setBinding(\.allTagIDs, tag.id))
                    }
                    if tags.isEmpty { Text(word("noTags", "尚无我的标签")).foregroundStyle(.workbenchDetail) }
                    DisclosureGroup(word("searchLogic", "匹配方式")) {
                        Picker(word("textTagLogic", "文字与标签"), selection: Binding(get: { query.textTagCombination ?? .all }, set: { query.textTagCombination = $0 })) {
                            Text(word("logicAll", "全部符合")).tag(SharedLibrarySearchCombination.all)
                            Text(word("logicAny", "任一符合")).tag(SharedLibrarySearchCombination.any)
                        }
                    }
                    Text(word("queryOnly", "此处只修改搜索条件，不给结果添加标签。")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }.toggleStyle(WorkbenchCheckboxStyle())
            }
        }.padding(WorkbenchDesign.Space.composerSide).workbenchPresentation()
    }

    private func contentConditionGroup(_ title: String, path: WritableKeyPath<SharedLibraryQuery, Set<WorkflowDataKind>>) -> some View {
        DisclosureGroup(title) {
            ForEach(SharedLibraryContentGroup.allCases, id: \.self) { group in
                let label = word("contentGroup." + group.rawValue)
                if tagSearch.isEmpty || label.localizedStandardContains(tagSearch) {
                    Toggle(label, isOn: Binding(get: { group.kinds.isSubset(of: query[keyPath: path]) }, set: { enabled in
                        if enabled { query[keyPath: path].formUnion(group.kinds) }
                        else { query[keyPath: path].subtract(group.kinds) }
                    }))
                }
            }
        }
    }
    private func factConditions(_ title: String, path: WritableKeyPath<SharedLibraryFactConditions, Set<String>>) -> some View {
        let known = Set(entries.flatMap { $0.item.facts[keyPath: path] })
        let selected = (query.facts ?? .init())[keyPath: path]
        return DisclosureGroup(title) {
            ForEach(known.union(selected).sorted(), id: \.self) { value in
                if tagSearch.isEmpty || value.localizedStandardContains(tagSearch) || factLabel(value, concept: path == \.concepts).localizedStandardContains(tagSearch) {
                    Toggle(factLabel(value, concept: path == \.concepts) + (known.contains(value) ? "" : " · " + word("unknownCondition", "当前范围未记录")), isOn: Binding(get: { selected.contains(value) }, set: { included in
                        var facts = query.facts ?? .init()
                        if included { facts[keyPath: path].insert(value) } else { facts[keyPath: path].remove(value) }
                        query.facts = facts.isEmpty ? nil : facts
                    }))
                }
            }
            if known.isEmpty && selected.isEmpty { Text(word("factUnrecorded", "当前范围尚未记录此项事实")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
        }
    }
    private func factLabel(_ value: String, concept: Bool = false) -> String {
        if concept { return SharedLibraryConceptPresentation.label(value, language: language) }
        if value.hasPrefix("content."), let kind = WorkflowDataKind(rawValue: String(value.dropFirst(8))) { return WorkflowCanvasPresentation.kind(kind, language: language) }
        if let definition = WorkflowRegistry.standard.operation(value)?.definition { return WorkflowCanvasPresentation.operationTitle(definition, language: language) }
        if let descriptor = ModelNodeCatalog.entries.first(where: { $0.modelIdentity == value }) { return ModelNodeUILocalization.title(descriptor, language: language) }
        return value
    }
    private func factTokens(_ path: WritableKeyPath<SharedLibraryFactConditions, Set<String>>) -> some View {
        ForEach((query.facts ?? .init())[keyPath: path].sorted(), id: \.self) { value in
            token(factLabel(value, concept: path == \.concepts)) { var facts = query.facts ?? .init(); facts[keyPath: path].remove(value); query.facts = facts.isEmpty ? nil : facts }
        }
    }

    private var searchTextBinding: Binding<String> {
        Binding(get: { state.draftText }, set: { state.draftText = String($0.prefix(256)) })
    }

    private func setBinding<Value: Hashable>(
        _ path: WritableKeyPath<SharedLibraryQuery, Set<Value>>, _ value: Value
    ) -> Binding<Bool> {
        Binding(get: { query[keyPath: path].contains(value) }, set: { included in
            if included { query[keyPath: path].insert(value) }
            else { query[keyPath: path].remove(value) }
        })
    }

    private var filterSummary: String {
        let current = query
        var parts: [String] = []
        func include(_ names: [String]) {
            if !names.isEmpty { parts.append(names.joined(separator: ", ")) }
        }
        let kindNames: [String] = current.kinds.map { kindName($0) }
        let inputNames: [String] = current.inputs.map { dataName($0) }
        let outputNames: [String] = current.outputs.map { dataName($0) }
        let contentNames: [String] = current.contentKinds.map { dataName($0) }
        let readinessNames: [String] = current.readiness.map { readinessName($0) }
        let compatibilityNames: [String] = current.compatibility.map { compatibilityName($0) }
        include(kindNames.sorted())
        include(current.roles.sorted())
        include(inputNames.sorted())
        include(outputNames.sorted())
        include(contentNames.sorted())
        include(readinessNames.sorted())
        include(compatibilityNames.sorted())
        include(tags.filter { current.anyTagIDs.contains($0.id) }.map(\.name))
        include(tags.filter { current.allTagIDs.contains($0.id) }.map(\.name))
        return parts.isEmpty ? word("noFilters", "未选择筛选") : parts.joined(separator: " · ")
    }

    private enum OrganizerTab: String, CaseIterable { case tags, folders, saved }

    private var organizer: some View {
        VStack(alignment: .leading, spacing: 10) {
            WorkbenchGlassSegments(title: word("organize", "整理资料库"), selection: $tab,
                choices: [(OrganizerTab.tags, word("myTags", "我的标签")), (.folders, word("folders", "分类")), (.saved, word("savedQueries", "智能筛选"))], owner: AnyHashable(ObjectIdentifier(store)))

            switch tab {
            case .tags: tagOrganizer
            case .folders: folderOrganizer
            case .saved: savedOrganizer
            }
            if let errorMessage { WorkbenchIssueText(raw: errorMessage.reason, key: errorMessage.code, arguments: errorMessage.arguments ?? [:]).foregroundStyle(.red).workbenchSheetFont(WorkbenchDesign.Font.caption) }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.workbenchMenuContext, "organize:\(ObjectIdentifier(store)):\(tab):\(String(describing: selectedTagID)):\(String(describing: selectedFolderID)):\(String(describing: selectedQueryID)):\(selectedKeys.sorted())")
        .workbenchCloseProtection(isDirty: !newName.isEmpty || renameDrafts.hasDrafts)
    }

    private var tagOrganizer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField(word("newTag", "新标签"), text: $newName)
                Button(word("create", "创建")) {
                    perform { _ = try store.createTags([newName]); newName = "" }
                }
            }
            List(selection: $selectedTagID) {
                ForEach(tags) { tag in
                    Text(tag.name).fontWeight(selectedTagID == tag.id ? .semibold : .regular)
                        .help(tag.name).tag(tag.id)
                        .workbenchListRow(selected: selectedTagID == tag.id)
                }
            }.workbenchListStyle()
            HStack {
                TextField(word("rename", "重命名"), text: renameBinding(
                    selectedTagID.map { .tag($0) },
                    canonical: selectedTagID.flatMap { store.metadata.tags[$0]?.name } ?? ""
                ))
                Button(word("rename", "重命名")) {
                    guard let id = selectedTagID else { return }
                    let item = SharedLibraryBrowserOrganizerItem.tag(id)
                    let name = renameDrafts.text(for: item, canonical: store.metadata.tags[id]?.name ?? "")
                    if perform({ try store.renameTags([id: name]) }) { renameDrafts.clear(item) }
                }.disabled(selectedTagID == nil)
                WorkbenchMenu(word("more")) {
                    WorkbenchMenuAction(word("addSelected", "给已选条目添加") + "…") {
                        guard let id = selectedTagID else { return }
                        openTagEditor(activityIDs: validSelection, add: [id])
                    }.disabled(selectedTagKeys.isEmpty)
                    WorkbenchMenuAction(word("removeSelected", "从已选条目移除") + "…") {
                        guard let id = selectedTagID else { return }
                        openTagEditor(activityIDs: validSelection, remove: [id])
                    }.disabled(selectedTagKeys.isEmpty)
                    WorkbenchMenuDivider()
                    WorkbenchMenuAction(word("delete", "删除"), role: .destructive) {
                        guard let id = selectedTagID else { return }
                        if perform({ try SharedLibraryBrowserLogic.deleteTag(id, store: store, state: state) }) {
                            selectedTagID = nil
                            renameDrafts.clear(.tag(id))
                        }
                    }
                } label: { Image(systemName: "ellipsis").padding(WorkbenchDesign.Space.block) }
                .accessibilityLabel(word("more")).help(word("more"))
                .disabled(selectedTagID == nil)
            }
        }
    }

    private var folderOrganizer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField(word("newFolder", "新分类"), text: $newName)
                Button(word("create", "创建")) {
                    perform { _ = try store.createFolder(name: newName, parentID: parentID); newName = "" }
                }
            }
            List(selection: $selectedFolderID) {
                ForEach(folderTree) { folder in
                    Text(String(repeating: "  ", count: folderDepth(folder.id)) + folder.name).fontWeight(selectedFolderID == folder.id ? .semibold : .regular)
                        .help(folder.name).tag(folder.id)
                        .workbenchListRow(selected: selectedFolderID == folder.id)
                }
            }
            .workbenchListStyle()
            .onChange(of: selectedFolderID) { _, id in
                parentID = id.flatMap { store.metadata.folders[$0]?.parentID }
            }
            HStack {
                TextField(word("rename", "重命名"), text: renameBinding(
                    selectedFolderID.map { .folder($0) },
                    canonical: selectedFolderID.flatMap { store.metadata.folders[$0]?.name } ?? ""
                ))
                Button(word("rename", "重命名")) {
                    guard let id = selectedFolderID else { return }
                    let item = SharedLibraryBrowserOrganizerItem.folder(id)
                    let name = renameDrafts.text(for: item, canonical: store.metadata.folders[id]?.name ?? "")
                    if perform({ try store.renameFolder(id, to: name) }) { renameDrafts.clear(item) }
                }.disabled(selectedFolderID == nil)
                WorkbenchMenu(word("more")) {
                    WorkbenchMenuAction(word("addSelected", "给已选条目添加")) {
                        guard let id = selectedFolderID else { return }
                        let values = selectedMetadataEntries
                        editFolderMembership(values, validations: values.map(tagValidation), folder: id, adding: true)
                    }.disabled(selectedMetadataKeys.isEmpty)
                    WorkbenchMenuAction(word("removeSelected", "从已选条目移除")) {
                        guard let id = selectedFolderID else { return }
                        let values = selectedMetadataEntries
                        editFolderMembership(values, validations: values.map(tagValidation), folder: id, adding: false)
                    }.disabled(selectedMetadataKeys.isEmpty)
                    WorkbenchMenuDivider()
                    WorkbenchMenuAction(word("delete", "删除"), role: .destructive) {
                        guard let id = selectedFolderID else { return }
                        if perform({ try SharedLibraryBrowserLogic.deleteFolder(id, store: store, state: state) }) {
                            selectedFolderID = nil
                            renameDrafts.clear(.folder(id))
                        }
                    }
                } label: { Image(systemName: "ellipsis").padding(WorkbenchDesign.Space.block) }
                .accessibilityLabel(word("more")).help(word("more"))
                .disabled(selectedFolderID == nil)
            }
            HStack {
                WorkbenchPicker(word("parent", "上级分类"), selection: $parentID) {
                    WorkbenchChoice(word("root", "顶层"), value:UUID?.none)
                    WorkbenchChoiceForEach(folders) { folder in WorkbenchChoice(folder.name, value:Optional(folder.id)) }
                }
                Button(word("move", "移动分类")) {
                    guard let id = selectedFolderID else { return }
                    perform { try store.moveFolder(id, under: parentID) }
                }.disabled(selectedFolderID == nil)
            }
            Text(word("folderNote", "分类可重复收录条目；不移动原文件。"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
        }
    }

    private var savedOrganizer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField(word("newQuery", "新智能筛选"), text: $newName)
                Button(word("saveQuery", "保存当前智能筛选")) {
                    perform {
                        let savedQuery = try SharedLibraryBrowserLogic.queryForSaving(query, scope: scope, store: store)
                        _ = try store.createSavedQuery(name: newName, query: savedQuery)
                        newName = ""
                    }
                }
            }
            List(selection: $selectedQueryID) {
                ForEach(saved) { item in
                    Text(item.name).fontWeight(selectedQueryID == item.id ? .semibold : .regular)
                        .help(item.name).tag(item.id)
                        .workbenchListRow(selected: selectedQueryID == item.id)
                }
            }.workbenchListStyle()
            HStack {
                TextField(word("rename", "重命名"), text: renameBinding(
                    selectedQueryID.map { .saved($0) },
                    canonical: selectedQueryID.flatMap { store.metadata.savedQueries[$0]?.name } ?? ""
                ))
                Button(word("rename", "重命名")) {
                    guard let id = selectedQueryID, let saved = store.metadata.savedQueries[id] else { return }
                    let item = SharedLibraryBrowserOrganizerItem.saved(id)
                    let name = renameDrafts.text(for: item, canonical: saved.name)
                    if perform({ try store.updateSavedQuery(id, name: name, query: saved.query) }) {
                        renameDrafts.clear(item)
                    }
                }.disabled(selectedQueryID == nil)
                WorkbenchMenu(word("more")) {
                    WorkbenchMenuAction(word("updateRules", "更新当前规则")) {
                        guard let id = selectedQueryID, let saved = store.metadata.savedQueries[id] else { return }
                        let item = SharedLibraryBrowserOrganizerItem.saved(id)
                        let name = renameDrafts.text(for: item, canonical: saved.name)
                        if perform({
                            let savedQuery = try SharedLibraryBrowserLogic.queryForSaving(query, scope: scope, store: store)
                            try store.updateSavedQuery(id, name: name, query: savedQuery)
                        }) {
                            renameDrafts.clear(item)
                            selectScope(.saved(id))
                        }
                    }
                    WorkbenchMenuAction(word("delete", "删除"), role: .destructive) {
                        guard let id = selectedQueryID else { return }
                        if perform({ try SharedLibraryBrowserLogic.deleteSavedQuery(id, store: store, state: state) }) {
                            selectedQueryID = nil
                            renameDrafts.clear(.saved(id))
                        }
                    }
                } label: { Image(systemName: "ellipsis").padding(WorkbenchDesign.Space.block) }
                .accessibilityLabel(word("more")).help(word("more"))
                .disabled(selectedQueryID == nil)
            }
            Text(word("smartNote", "智能筛选按规则显示条目，不能手工添加成员。"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
        }
    }

    private func renameBinding(
        _ item: SharedLibraryBrowserOrganizerItem?, canonical: String
    ) -> Binding<String> {
        Binding(
            get: { renameDrafts.text(for: item, canonical: canonical) },
            set: { renameDrafts.set($0, for: item) }
        )
    }
    @discardableResult private func perform(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            state.reconcile(using: store)
            errorMessage = nil
            return true
        }
        catch {
            if let issue = error as? SharedLibraryBrowserIssue {
                switch issue {
                case .folderCannotBeSaved:
                    errorMessage = WorkflowIssue("folderNotSaved", code: "baseline02.library.folderNotSaved")
                case .conflictingKindScope:
                    errorMessage = WorkflowIssue("conflictingScope", code: "baseline02.library.conflictingScope")
                }
            } else {
                errorMessage = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
            }
            return false
        }
    }
    private func selectScope(_ value: SharedLibraryBrowserScope) {
        perform { try state.selectScope(value, using: store) }
    }
    private func rejectFolderDrop() -> Bool {
        errorMessage = SharedLibraryBrowserLogic.invalidDrop
        return false
    }
    private func acceptDrop(_ values: [String], action: (Set<String>) throws -> Void) -> Bool {
        guard let keys = SharedLibraryBrowserLogic.validatedDropKeys(values, entries: entries) else { return rejectFolderDrop() }
        do {
            try action(Set(entries.filter { keys.contains($0.id) }.map { $0.item.key }))
            state.reconcile(using: store)
            errorMessage = nil
            return true
        }
        catch { errorMessage = WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed"); return false }
    }
    private func dispatchFunction(_ action: SharedLibraryBrowserAction, entry: SharedLibraryBrowserEntry, function: String) {
        guard !pickerViewOnly(entry), modelFunctions(entry).contains(where: { $0.id == function }),
              let current = SharedModelLibraryCard.resolve(entry, function: function, current: entries),
              SharedLibraryBrowserLogic.allows(action, entry: current) else {
            errorMessage = WorkflowIssue("staleEntry", code: "baseline02.library.staleEntry"); return
        }
        if case .add = action {
            if let reason = insertionIssue(current) { errorMessage = SharedLibraryBrowserLogic.insertionFailure(for: current, controller: insertionController); return }; onAdd(current)
        } else if case .use = action { if needsDownload(current) { onPrepare(current) } else { onUse(current) } }
    }
    private func dispatch(_ action: SharedLibraryBrowserAction, key: String) {
        guard let current = SharedLibraryBrowserLogic.currentEntry(
            key: key, entries: entries, action: action
        ) else {
            errorMessage = WorkflowIssue("staleEntry", code: "baseline02.library.staleEntry")
            return
        }
        switch action {
        case .use: guard !pickerViewOnly(current) else { return }; if needsDownload(current) { onPrepare(current) } else { onUse(current) }
        case .add:
            if let reason = insertionIssue(current) { errorMessage = SharedLibraryBrowserLogic.insertionFailure(for: current, controller: insertionController); return }
            onAdd(current)
        case .preview: onPreview(current)
        case .location: onLocation(current)
        case .prepare: if !pickerViewOnly(current) { onPrepare(current) }
        }
    }
    private func acceptCollectionDrop(_ values: [WorkflowCanvasTransfer], into target: SharedLibraryBrowserScope) -> Bool {
        guard onCollect != nil, let controller = insertionController else {
            if case .folder = target { return rejectFolderDrop() }
            return false
        }
        let payload: (owner: WorkflowAssetLibraryOwner, items: [WorkflowLibraryDropItem])
        do { payload = try SharedLibraryBrowserLogic.collectionPayload(values, owner: controller.assetLibraryOwner, into: target) }
        catch {
            if case .folder = target { errorMessage = error }
            return false
        }
        if case .saved = target { errorMessage = WorkflowIssue("container.savedDrop", code: "container.savedDrop"); return true }
        if case .tag = target { errorMessage = WorkflowIssue("container.tagDrop", code: "container.tagDrop"); return true }
        let folder: UUID? = { if case .folder(let id) = target { return id }; return nil }()
        if folder != nil, errorMessage == SharedLibraryBrowserLogic.invalidDrop { errorMessage = nil }
        let requestID = UUID()
        collectionNoticeIntent = requestID; collectionFeedback = nil; collectionNotice = nil; collectionNoticeCode = nil; collectedLocation = nil
        Task {
            do {
                let sources = try await controller.resolveLibraryDrop(payload.items, owner: payload.owner)
                let id = try await controller.requestCollection(sources, owner: payload.owner, folderID: folder, requestID: requestID)
                if collectionNoticeIntent == requestID, insertionController === controller, controller.assetLibraryOwner == payload.owner {
                    collectionFeedback = .init(requestID: id, context: .init(controller: controller, source: .sources(sources), name: workflowText(language, "container.selected") + " \(sources.count)"))
                    refreshCollectionFeedback()
                }
                await controller.processCollectionRequests { request in
                    try store.applyCollectionOrganization(request, runs: controller.runs)
                }
                if collectionNoticeIntent == requestID { refreshCollectionFeedback() }
            } catch { if collectionNoticeIntent == requestID, insertionController === controller, controller.assetLibraryOwner == payload.owner { collectionNotice = error.localizedDescription; collectionNoticeCode = (error as? WorkflowIssue)?.code ?? "container.issue.collectionSavePending"; collectedLocation = nil } }
        }
        return true
    }
    private func refreshCollectionFeedback() {
        guard let feedback = collectionFeedback else { return }
        switch feedback.status(in: insertionController) {
        case .pending:
            collectionNoticeCode = "container.collectionPending"; collectionNotice = "Collection pending."; collectedLocation = nil
        case .completed:
            if !feedback.durablyCompleted {
                var confirmed = feedback; confirmed.acknowledgeCompletion(in: insertionController); collectionFeedback = confirmed
            }
            // Completion proves persistence, not whether this query hides every
            // source. Keep the precise reveal action without inventing filtering.
            collectionNoticeCode = "container.collected"; collectionNotice = "Collection saved."; collectedLocation = feedback.context
        case .failed(let reason):
            collectionNotice = reason.reason; collectionNoticeCode = reason.code; collectedLocation = nil
        case .obsolete:
            collectionNotice = nil; collectionNoticeCode = nil; collectedLocation = nil; collectionFeedback = nil; collectionNoticeIntent = nil
        }
    }
    private func dragEntries(for key: String) -> [SharedLibraryBrowserEntry] {
        guard let current = entries.first(where: { $0.id == key }) else { return [] }
        return selectedKeys.contains(key) ? visible.filter { selectedKeys.contains($0.id) } : [current]
    }
    private func dragPreview(for key: String) -> some View {
        let selected = dragEntries(for: key)
        let valid = !selectedKeys.contains(key) || selected.count == validSelection.count
        return Label(valid ? (selected.count == 1 ? selected[0].item.title : workflowText(language, "container.selected") + " \(selected.count)") : workflowText(language, "container.hiddenSelection"), systemImage: "doc.on.doc")
            .font(.callout).lineLimit(2).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
    private func dragProvider(for key: String) -> NSItemProvider {
        dragProvider(for: key, using: insertionController)
    }
    // The actual view route is also checked with a captured controller in tests.
    func dragProvider(for key: String, using controller: WorkflowController?) -> NSItemProvider {
        guard let current = entries.first(where: { $0.id == key }) else { return NSItemProvider() }
        // Only the project collection owns multi-source/runtime transfers.
        // Quick/Chat keep their existing asset payload even while a canvas is open.
        if onCollect != nil, let controller, let owner = controller.assetLibraryOwner, current.item.kind == .asset {
            let selected = dragEntries(for: key)
            guard !selectedKeys.contains(key) || selected.count == validSelection.count else {
                errorMessage = WorkflowIssue("container.hiddenSelection", code: "container.hiddenSelection")
                return NSItemProvider()
            }
            guard !selected.isEmpty, selected.count <= 64, selected.allSatisfy({ $0.item.assetFacts?.projectID == owner.projectID && $0.item.assetFacts?.instanceID == owner.instanceID }) else { return NSItemProvider() }
            // Capture when dragging starts, not when hover enters a destination.
            let capture = Task { @MainActor () throws -> Data in
                var items: [WorkflowLibraryDropItem] = []
                for entry in selected {
                    if let source = entry.collectionSource { items.append(.source(source)) }
                    else if let readPreview { items.append(.original(try await readPreview(entry).token)) }
                    else { throw WorkflowIssue(workflowText(language, "container.stale"), code: "container.stale") }
                }
                guard controller.assetLibraryOwner == owner else { throw WorkflowIssue(workflowText(language, "container.stale"), code: "container.stale") }
                return try WorkflowCanvasTransfer.libraryItems(owner: owner, items: items).encoded()
            }
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.workflowCanvasItem.identifier, visibility: .ownProcess) { completion in
                let progress = Progress(totalUnitCount: 1)
                progress.cancellationHandler = { capture.cancel() }
                Task { do { completion(try await capture.value, nil); progress.completedUnitCount = 1 } catch { completion(nil, error) } }
                return progress
            }
            return provider
        }
        return SharedLibraryBrowserLogic.dragProvider(for: current, controller: controller)
    }
    private func folderDepth(_ id: UUID) -> Int {
        var depth = 0
        var current = store.metadata.folders[id]?.parentID
        var seen: Set<UUID> = [id]
        while let parent = current, depth < 4, seen.insert(parent).inserted {
            depth += 1; current = store.metadata.folders[parent]?.parentID
        }
        return depth
    }
    private func isCurrentChoice(_ entry: SharedLibraryBrowserEntry) -> Bool {
        guard selectingQuickModel, case .operation(_, let id?) = entry.selection else { return false }
        return pickerIdentity == id && entry.item.readiness == .available && !requiresFiles(id)
    }
    private func pickerViewOnly(_ entry: SharedLibraryBrowserEntry) -> Bool {
        selectingQuickModel && ((isCurrentChoice(entry) && (preferredOperation == nil || modelFunctions(entry).isEmpty)) || pickerReason(entry) != nil ||
            PickerModelFacts(entry: entry, inventory: pickerInventory).viewOnly)
    }
    private func canUse(_ entry: SharedLibraryBrowserEntry) -> Bool {
        !pickerViewOnly(entry) && SharedLibraryBrowserLogic.allows(.use, entry: entry)
    }
    private func canAdd(_ entry: SharedLibraryBrowserEntry) -> Bool {
        SharedLibraryBrowserLogic.allows(.add, entry: entry) && insertionIssue(entry) == nil
    }
    private func insertionIssue(_ entry: SharedLibraryBrowserEntry) -> String? {
        SharedLibraryBrowserLogic.insertionIssue(for: entry, controller: insertionController, language: language)
    }
    private func canPreview(_ entry: SharedLibraryBrowserEntry) -> Bool {
        SharedLibraryBrowserLogic.allows(.preview, entry: entry)
    }
    private func prepareLabel(for entry: SharedLibraryBrowserEntry) -> String {
        switch entry.item.readiness {
        case .unprepared: word("prepare", "准备")
        case .unknown: word("checkPreparation", "检查准备状态")
        case .unavailable, .unsupported, .available: word("prepareInfo", "查看准备信息")
        }
    }
    private func kindList(_ kinds: Set<WorkflowDataKind>) -> String {
        kinds.isEmpty ? word("none", "无") : kinds.map(dataName).sorted().joined(separator: " · ")
    }
    private func icon(_ kind: SharedLibraryItemKind) -> String {
        switch kind {
        case .model: "cpu"
        case .component: "puzzlepiece"
        case .program: "chevron.left.forwardslash.chevron.right"
        case .tool: "wrench.and.screwdriver"
        case .asset: "photo.on.rectangle"
        }
    }
    private func kindName(_ kind: SharedLibraryItemKind) -> String {
        switch kind {
        case .model: word("kind.model", "模型")
        case .component: word("kind.component", "组件")
        case .program: word("kind.program", "程序")
        case .tool: word("kind.tool", "工具")
        case .asset: CommonText.asset.text(language)
        }
    }
    private func readinessName(_ readiness: SharedLibraryReadiness) -> String {
        switch readiness {
        case .available: word("ready.available", "可用")
        case .unprepared: word("ready.unprepared", "未准备")
        case .unavailable: word("ready.unavailable", "不可用")
        case .unsupported: word("ready.unsupported", "不支持")
        case .unknown: word("ready.unknown", "未知")
        }
    }
    private func compatibilityName(_ value: Bool?) -> String {
        compatibilityName(SharedLibraryCompatibility(value))
    }
    private func compatibilityName(_ value: SharedLibraryCompatibility) -> String {
        switch value {
        case .compatible: word("compat.compatible", "兼容")
        case .incompatible: word("compat.incompatible", "不兼容")
        case .unknown: word("compat.unknown", "未知")
        }
    }
    private func dataName(_ kind: WorkflowDataKind) -> String {
        workflowText(language, "workflow.kind." + kind.rawValue, fallback: kind.rawValue)
    }
}
