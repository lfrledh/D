import DWorkbench
import Observation
import SwiftUI

/// Local remembered names and stable aliases; deletion never changes the bound UUID.
struct SharedLibraryTagPresentation {
    private(set) var names: [UUID: String] = [:]
    private(set) var aliases: [UUID: Int] = [:]
    mutating func observe(tags: [UUID: SharedLibraryTag], requested: Set<UUID>) {
        for tag in tags.values { names[tag.id] = tag.name }
        for id in requested.union(tags.keys).sorted(by: { $0.uuidString < $1.uuidString }) where aliases[id] == nil {
            aliases[id] = aliases.count + 1
        }
    }
    func title(_ id: UUID, tags: [UUID: SharedLibraryTag], missing: String) -> String {
        if let tag = tags[id] { return tag.name }
        return missing + " · " + (names[id].map { $0 + " · " } ?? "") + String(aliases[id] ?? 0)
    }
}

@MainActor @Observable final class WorkflowResultQueryState {
    struct Identity: Hashable {
        let owner: ObjectIdentifier
        let assetGeneration: UInt64
        let references: [WorkflowAssetReference]
        @MainActor init(controller: WorkflowController, references: [WorkflowAssetReference]) {
            owner = ObjectIdentifier(controller.services.store); assetGeneration = controller.displayAssetGeneration; self.references = references
        }
    }
    var query = SharedLibraryQuery()
    var tagPresentation = SharedLibraryTagPresentation()
    private(set) var items: [WorkflowAssetReference: SharedLibraryItem] = [:]
    private(set) var identity: Identity?
    private(set) var failure: WorkflowIssue?
    private(set) var isLoading = false
    private var generation: UUID?
    func invalidate() { generation = nil; identity = nil; items = [:]; failure = nil; isLoading = false }
    func load(identity: Identity, read: () async throws -> [ProjectAssetMetadataSnapshot]) async {
        let generation = UUID(); self.generation = generation
        if self.identity?.owner != identity.owner || self.identity?.references != identity.references { items = [:] }
        self.identity = identity; failure = nil; isLoading = true
        defer { if self.generation == generation { isLoading = false } }
        do {
            let values = try await read()
            guard !Task.isCancelled, self.generation == generation, self.identity == identity else { return }
            let byID = Dictionary(values.map { ($0.asset.id, $0) }, uniquingKeysWith: { first, _ in first })
            var updated: [WorkflowAssetReference: SharedLibraryItem] = [:]
            for reference in identity.references {
                guard let value = byID[reference.assetID], value.projectID == reference.projectID else { continue }
                // Ambiguous versions do not borrow another version's model or ancestry.
                let facts = value.record?.reference == reference ? value.facts : SharedLibraryAssetFacts(
                    projectID: value.projectID, instanceID: value.instanceID, note: value.asset.note, favorite: value.asset.isFavorite,
                    width: value.asset.metadata.width, height: value.asset.metadata.height, registeredAt: value.asset.createdAt,
                    occurrences: value.occurrences)
                updated[reference] = .init(key: "asset:" + reference.projectID.uuidString + ":" + reference.assetID.uuidString,
                    title: value.asset.name, detail: value.projectName, kind: .asset, contentKind: reference.kind, assetFacts: facts)
            }
            items = updated
        } catch {
            guard !Task.isCancelled, self.generation == generation, self.identity == identity else { return }
            failure = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }
    /// A result filter can outlive a tag. Keep every condition visible and removable
    /// without silently rewriting the draft, other conditions or Store history.
    static func tagConditions(_ ids: Set<UUID>, store: SharedLibraryStore,
                              missingLabel: String) -> [(id: UUID, title: String)] {
        ids.map { id in
            (id: id, title: store.metadata.tags[id]?.name ?? missingLabel)
        }.sorted { $0.title == $1.title ? $0.id.uuidString < $1.id.uuidString : $0.title < $1.title }
    }

    static func references(in value: WorkflowValue) -> [WorkflowAssetReference] {
        let values: [WorkflowAssetReference]
        switch value {
        case .asset(let reference): values = [reference]
        case .collection(let candidates): values = candidates.compactMap(\.asset)
        case .data(let datum): values = datum.assetReferences
        case .receipt: values = []
        }
        var seen = Set<WorkflowAssetReference>()
        return values.filter { seen.insert($0).inserted }
    }
    func keepsVisible(_ value: WorkflowValue, store: SharedLibraryStore?) -> Bool {
        // Unpublished failures and non-asset values carry decisions/diagnostics, not filterable assets.
        if case .collection(let candidates) = value, candidates.contains(where: { $0.asset == nil }) { return true }
        let assets = Self.references(in: value)
        return assets.isEmpty || assets.contains { matches($0, store: store) }
    }
    func matches(_ reference: WorkflowAssetReference, store: SharedLibraryStore?) -> Bool {
        guard let store else { return true }
        let item = items[reference] ?? SharedLibraryItem(key: "asset:" + reference.projectID.uuidString + ":" + reference.assetID.uuidString, title: reference.assetID.uuidString, kind: .asset, contentKind: reference.kind)
        return store.matches(item, query: query)
    }
}

struct WorkflowResultQueryControls: View {
    @Bindable var state: WorkflowResultQueryState
    let store: SharedLibraryStore
    let scope: SharedLibraryQueryScope?
    var scopeDescription: String? = nil
    @State private var expanded = false
    @State private var filters = false
    @State private var saveRequest: SharedLibrarySaveQueryRequest?
    @Environment(\.dLanguageStore) private var language
    private func t(_ key: String, _ zh: String = "", _ en: String = "") -> String { metadataText(language, key, zh, en) }
    private var query: Binding<SharedLibraryQuery> { Binding(get: { state.query }, set: { var value = $0; value.scope = nil; state.query = value }) }
    private var token: String { String(describing: state.identity) + String(describing: scope) + String(describing: ObjectIdentifier(store)) }
    private var scopeTitle: String {
        scopeDescription ?? scope.map { SharedLibraryScopeSummary.readable($0, text: t) } ?? t("displayedResults")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup(t("resultFilters"), isExpanded: $expanded) {
                Text(scopeTitle).workbenchSheetFont(WorkbenchDesign.Font.caption)
                Text(t("localResults")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                TextField(t("searchResults"), text: $state.query.text).textFieldStyle(WorkbenchGlassTextFieldStyle())
                VStack(spacing: 0) {
                    WorkbenchActionRow(t("filters"), icon: "line.3.horizontal.decrease") { filters = true }
                        .workbenchPopover(isPresented: $filters, title: workflowText(language, "childPanel.name.filters")) {
                            SharedLibraryFilterEditor(query: state.query, token: token, store: store, items: Array(state.items.values), context: .init(), allowsScopeEditing: false, scopeTitle: scopeTitle,
                                current: { (state.query, token) }, apply: { query.wrappedValue = $0 }, close: { filters = false })
                        }
                    WorkbenchActionRow(workflowText(language, "layoutInteraction.saveFilter"), icon: "bookmark") {
                        guard let scope else { return }
                        var captured = state.query; captured.scope = scope
                        saveRequest = .init(query: captured, scopeTitle: scopeTitle, tagTitles: Dictionary(uniqueKeysWithValues: captured.allTagIDs.union(captured.anyTagIDs).map { ($0, state.tagPresentation.title($0, tags: store.metadata.tags, missing: t("deletedTagCondition"))) }))
                    }.disabled(scope == nil)
                }
            }
            if !state.query.text.isEmpty {
                Button { state.query.text = "" } label: { Label(state.query.text, systemImage: "xmark.circle") }.buttonStyle(WorkbenchGlassButtonStyle(compact: true)).help(state.query.text)
            }
            tagConditions(state.query.allTagIDs, path: \.allTagIDs, title: t("allTags"))
            tagConditions(state.query.anyTagIDs, path: \.anyTagIDs, title: t("anyTags"))
            SharedLibraryQuerySummary(query: state.query, remove: { state.query = $0 })
            if state.query.properties != nil && !state.isLoading && state.failure == nil {
                SharedLibraryPropertySummary(query: query, items: Array(state.items.values), context: .init(), store: store, fixedScopeDescription: scopeTitle)
            }
            if state.isLoading { Text(t("indexing")) }
            else if let issue = state.failure { Text(workbenchIssueSummary(issue, language: language)).foregroundStyle(.orange) }
            else if state.identity == nil || state.items.count < (state.identity?.references.count ?? 0) {
                Text(t("incompleteIndex"))
            } else {
                Text(t("uniqueAssets") + " \((state.identity?.references ?? []).filter { state.matches($0, store: store) }.count)/\(state.identity?.references.count ?? 0)")
            }
            if state.query != SharedLibraryQuery() {
                Button(t("clearQuery")) { state.query = .init() }
            }
        }.workbenchSheetFont(WorkbenchDesign.Font.caption)
        .onAppear { rememberTags() }
        .onChange(of: store.metadata) { _, _ in rememberTags() }
        .onChange(of: state.query) { _, _ in rememberTags() }
        .workbenchSheet(item: $saveRequest, title: workflowText(language, "childPanel.name.query"), size: .form) { request in
            SharedLibrarySaveQuerySheet(request: request, store: store) { saveRequest = nil }
        }
    }
    private func rememberTags() { state.tagPresentation.observe(tags: store.metadata.tags, requested: state.query.allTagIDs.union(state.query.anyTagIDs)) }
    private func tagConditions(_ ids: Set<UUID>, path: WritableKeyPath<SharedLibraryQuery, Set<UUID>>, title: String) -> some View {
        ForEach(WorkflowResultQueryState.tagConditions(ids, store: store, missingLabel: t("deletedTagCondition")), id: \.id) { condition in
            HStack {
                let label = title + ": " + state.tagPresentation.title(condition.id, tags: store.metadata.tags, missing: t("deletedTagCondition"))
                Button { state.query[keyPath: path].remove(condition.id) } label: {
                    Label(label, systemImage: "xmark.circle")
                }.buttonStyle(WorkbenchGlassButtonStyle(compact: true)).help(label)
                if store.metadata.tags[condition.id] == nil { WorkflowTechnicalDetails(value: condition.id.uuidString) }
            }
        }
    }
}
