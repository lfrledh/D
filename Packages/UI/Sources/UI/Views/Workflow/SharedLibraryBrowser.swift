import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// One visible receipt follows the existing project-owned request; it never drains
/// or retries work. A replaced owner cannot publish a stale success destination.
struct SharedLibraryCollectionFeedback {
    enum Status: Equatable { case pending, completed, failed(DIssue), obsolete }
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
    var issue: DIssue?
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
            var position = ScrollPosition(idType: String.self); position.scrollTo(id: ModelNodeCatalog.restoredFamilyPath(family), anchor: .top)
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
    var entries: [SharedLibraryBrowserEntry] {
        guard headerOnly else { return initialEntries }
        guard showFilters || showOrganizer || showTags || tagRequest != nil || compactDetailKey != nil else { return [] }
        return headerEntryProvider?() ?? initialEntries
    }
    let store: SharedLibraryStore
    let compact: Bool
    let onCollect: (([SharedLibraryBrowserEntry], Bool) -> Void)?
    let onUse: (SharedLibraryBrowserEntry) -> Void
    let onAdd: (SharedLibraryBrowserEntry) -> Void
    let onPreview: (SharedLibraryBrowserEntry) -> Void
    let onExternalCopy: ((SharedLibraryBrowserEntry) -> Void)?
    private let onExport: ((SharedLibraryBrowserEntry, @escaping () -> Bool) -> Void)?
    let readPreview: (@MainActor @Sendable (SharedLibraryBrowserEntry) async throws -> ProjectReadOnlyContent)?
    let onLocation: (SharedLibraryBrowserEntry) -> Void
    let onPrepare: (SharedLibraryBrowserEntry) -> Void
    let onImport: () -> Void
    let allowsImport: Bool
    let canvasMode: WorkflowCanvasLibraryMode?
    private let scopeDescription: String
    let importTargetDescription: String
    let queryContext: SharedLibraryQueryContext
    let annotationSave: (SharedLibraryBrowserEntry) -> SharedLibraryAnnotationSave?
    let tagValidation: (SharedLibraryBrowserEntry) -> (() throws -> Void)
    private var captureFileImport: (() -> WorkbenchAssetImportCommand?)?
    var headerOnly = false
    var selectingQuickModel = false
    var pickerInventory: ModelLibrarySnapshot?
    private var inventoryOwner: ProjectSession?

    private var downloadNeeded: (String, String) -> Bool = { _, _ in false }
    var pickerReason: (SharedLibraryBrowserEntry) -> String? = { _ in nil }
    var pickerIdentity: String?
    var preferredOperation: String?
    private var acceptsFunction: (String, String) -> Bool = { _, _ in true }
    var requiresFiles: (String) -> Bool = { _ in false }
    func quickModelSelection(_ value: Bool, current: String? = nil, inventory: ModelLibrarySnapshot? = nil, owner: ProjectSession? = nil,
                             reason: @escaping (SharedLibraryBrowserEntry) -> String? = { _ in nil },
                             preferred: String? = nil,
                             download: @escaping (String, String) -> Bool = { _, _ in false },
                             accepts: @escaping (String, String) -> Bool = { _, _ in true },
                             needsFiles: @escaping (String) -> Bool = { _ in false }) -> Self {
        var copy = self
        copy.selectingQuickModel = value
        copy.pickerInventory = inventory
        copy.inventoryOwner = owner
        if value { copy.pickerReason = reason; copy.downloadNeeded = download; copy.pickerIdentity = current; copy.preferredOperation = preferred; copy.acceptsFunction = accepts; copy.requiresFiles = needsFiles }
        return copy
    }

    func modelFunctions(_ entry: SharedLibraryBrowserEntry) -> [WorkflowOperationDefinition] {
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

    func needsDownload(_ entry: SharedLibraryBrowserEntry) -> Bool {
        guard selectingQuickModel, entry.item.readiness != .available,
              case .operation(let op, let id?) = entry.selection else { return false }
        return downloadNeeded(op, id)
    }
    func useTitle(_ entry: SharedLibraryBrowserEntry) -> String {
        if needsDownload(entry) { return workflowText(language, "workflow.node.prepare.download") + "…" }
        if case .operation(_, let id?) = entry.selection, requiresFiles(id) || entry.item.readiness != .available {
            return workflowText(language, "library.locateModel")
        }
        return workflowText(language, "library.useModel")
    }

    @Environment(\.dLanguageStore) var language
    @Environment(\.workflowNodeLibraryActions) var nodeLibraryActions
    @Environment(\.chatDisplayPreferences) var displayPreferences
    @Environment(\.colorScheme) private var colorScheme
    var canvasNodeList: Bool { compact && (canvasMode == .nodes || canvasMode == .programs) }
    private func sidebarFont(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * CGFloat(displayPreferences.textPointSize) / WorkbenchDesign.Font.body, weight: weight)
    }
    private var sidebarPalette: WorkbenchPalette { displayPreferences.resolvedAppearance.palette(for: colorScheme) }
    @Environment(\.workflowLibraryContext) var workflowContext
    @Environment(\.workflowLibraryInsertionController) var insertionController
    @State var state: SharedLibraryBrowserState
    @State private var commandScope = WorkbenchCommandScope()
    @Environment(\.workbenchContentVisible) var contentVisible
    @State var featureHelp = WorkbenchHelpStore()
    @State var showFilters = false
    @State var saveQueryRequest: SharedLibrarySaveQueryRequest?
    @State var showOrganizer = false
    @State var compactDetailKey: String?
    @Environment(\.workflowContainerNavigation) var containerNavigation
    @State var collectionNotice: String?
    @State var collectionNoticeCode: String?
    @State var collectedLocation: WorkflowLibraryContext?
    @State var collectionFeedback: SharedLibraryCollectionFeedback?
    @State var collectionNoticeIntent: UUID?
    var errorMessage: DIssue? {
        get { state.issue }
        nonmutating set { state.issue = newValue }
    }
    struct TagRequest: Identifiable {
        let id = UUID()
        let targets: [SharedLibraryTagTarget]
        let validations: [() throws -> Void]
        var add: Set<UUID> = []
        var remove: Set<UUID> = []
    }
    @State var tagRequest: TagRequest?
    @State var tab: OrganizerTab = .tags
    @State var newName = ""
    @State var renameDrafts = SharedLibraryBrowserRenameDrafts()
    @State var selectedTagID: UUID?
    @State var selectedFolderID: UUID?
    @FocusState var searchFocused: Bool
    @State private var keyboardNavigation = false
    @FocusState var entryKeyboardFocus: String?
    @State var showTags = false
    @State var tagSearch = ""
    @State var selectedQueryID: UUID?
    @State var parentID: UUID?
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

    var query: SharedLibraryQuery {
        get { state.effectiveQuery(using: store) }
        nonmutating set {
            guard (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
            var next = newValue
            if next.text == query.text { next.text = state.draftText }
            state.setDraftQuery(next)
        }
    }
    var scope: SharedLibraryBrowserScope { state.scope }
    var selectedKeys: Set<String> {
        get { state.selectedKeys }
        nonmutating set { state.selectedKeys = newValue }
    }
    var focusedKey: String? {
        get { state.focusedKey }
        nonmutating set { state.focusedKey = newValue }
    }

    func word(_ key: String, _ fallback: String = "") -> String {
        workflowText(language, "baseline02.library." + key, fallback: fallback)
    }
    var tags: [SharedLibraryTag] { store.metadata.tags.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    var folders: [SharedLibraryFolder] { store.metadata.folders.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    var folderTree: [SharedLibraryFolder] {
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
    var saved: [SharedLibrarySavedQuery] { store.metadata.savedQueries.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    var validSelection: Set<String> { selectedKeys.intersection(Set(entries.map(\.id))) }
    var selectedTagKeys: Set<String> { Set(SharedLibraryBrowserLogic.tagEditEntries(validSelection, in: entries).map { $0.item.key }) }
    var selectedMetadataEntries: [SharedLibraryBrowserEntry] { SharedLibraryBrowserLogic.tagEditEntries(validSelection, in: entries) }
    var selectedMetadataKeys: Set<String> { Set(selectedMetadataEntries.map { $0.item.key }) }
    private var selectedEntry: SharedLibraryBrowserEntry? {
        entries.first { $0.id == focusedKey } ?? entries.first { validSelection.contains($0.id) }
    }
    var eligibleEntries: [SharedLibraryBrowserEntry] {
        guard let workflowContext else { return entries }
        guard let insertionController, workflowContext.isCurrent(in: insertionController) else { return [] }
        return entries.filter { workflowContext.includes($0) }
    }
    var visibleResult: Result<[SharedLibraryBrowserEntry], Error> {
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
    var visible: [SharedLibraryBrowserEntry] { (try? visibleResult.get()) ?? [] }

    private var exportMenuCommand: WorkbenchGenerationCommand? {
        guard selectedKeys.count == 1, let item = visible.first(where: { selectedKeys.contains($0.id) }) else { return nil }
        return exportCommand(for: item, requireSingleSelection: true)
    }

    func exportCommand(for item: SharedLibraryBrowserEntry, requireSingleSelection: Bool) -> WorkbenchGenerationCommand? {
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
                                errorMessage = DIssue(presenting: error, fallbackCode: "rc.image.unreadable")
                            }
                        }
                        return true
                    }
                } catch { errorMessage = DIssue(presenting: error, fallbackCode: "rc.image.unreadable"); return false }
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
                    errorMessage = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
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

    var navigationScroll: Binding<ScrollPosition> {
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

    var showsResourceGrid: Bool {
        scope == .assets(.image) || scope == .assets(.video) || canvasMode == .image || canvasMode == .video || (canvasMode == nil && query.contentKinds.count == 1 && (query.contentKinds.contains(.image) || query.contentKinds.contains(.video)))
    }

    var resourceGrid: some View {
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

    func visibleModels(in entries: [SharedLibraryBrowserEntry]) -> [SharedLibraryBrowserEntry] {
        entries.filter { $0.item.kind == .model && (state.modelModality == nil
            || SharedModelLibraryCard.descriptor($0)?.modality == state.modelModality) }
    }

    var modelGroups: some View {
        let models = visibleModels(in: visible)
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
    func statusLabel(_ entry: SharedLibraryBrowserEntry) -> String {
        let fallback = readinessName(entry.item.readiness)
        guard entry.item.kind == .model, case .operation(_, let id?) = entry.selection else { return fallback }
        let checking = inventoryOwner?.explicitModelChecking.contains(id) == true
        guard checking || entry.item.readiness == .unknown || entry.item.readiness == .available else { return fallback }
        return SidebarModelStatus.label(checking: checking, identity: id,
            preferred: inventoryOwner?.workflowInstallationID(for: id), inventory: pickerInventory,
            language: language) ?? fallback
    }
    private func modelCard(_ entry: SharedLibraryBrowserEntry, facts: PickerModelFacts? = nil) -> some View {
        let identity: String? = { if case .operation(_, let id) = entry.selection { return id }; return nil }()
        return SharedModelVariantCard(entry: entry, selected: selectedKeys.contains(entry.id), focused: entryKeyboardFocus == entry.id,
            readiness: statusLabel(entry), query: query.text, selectingQuickModel: selectingQuickModel, canvasSidebar: canvasNodeList,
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

    var operationNavigation: some View {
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

}
