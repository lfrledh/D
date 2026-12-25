import DWorkbench
import SwiftUI

/// Only fields scroll. The action pair uses the wider label and stays outside the scroll view.
struct SharedLibraryForm<Fields: View>: View {
    let primary: String
    var disabled = false
    var cancelTitle: String? = nil
    var cancelHelp: String? = nil
    var primaryHelp: String? = nil
    var primaryAccessibilityLabel: String? = nil
    let cancel: () -> Void
    let submit: () -> Void
    @ViewBuilder var fields: () -> Fields
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        VStack(spacing: WorkbenchDesign.Space.composerSide) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.composerSide) {
                    fields()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            LibraryFormActionsLayout {
                Button(action: cancel) { label(cancelTitle ?? metadataText(language, "cancel")) }
                    .buttonStyle(WorkbenchGlassButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .workbenchHelp(cancelHelp)
                Button(action: submit) { label(primary) }
                    .buttonStyle(WorkbenchPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction).disabled(disabled)
                    .accessibilityLabel(primaryAccessibilityLabel ?? primary)
                    .workbenchHelp(primaryHelp)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .layoutPriority(1)
        }.padding(WorkbenchDesign.Space.composerSide)
    }

    private func label(_ title: String) -> some View {
        Text(title).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, WorkbenchDesign.Space.block).padding(.vertical, WorkbenchDesign.Space.compactInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LibraryFormActionsLayout: Layout {
    private let spacing = WorkbenchDesign.Space.block

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let naturalWidth = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let available = max(0, (proposal.width ?? .infinity) - spacing)
        let width = min(naturalWidth, available / 2)
        let height = subviews.map { $0.sizeThatFits(.init(width: width, height: nil)).height }.max() ?? 0
        return CGSize(width: width * 2 + spacing, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = max(0, bounds.width - spacing) / 2
        for (index, view) in subviews.enumerated() {
            view.place(at: .init(x: bounds.minX + CGFloat(index) * (width + spacing), y: bounds.minY),
                       anchor: .topLeading, proposal: .init(width: width, height: bounds.height))
        }
    }
}

struct SharedLibraryQueryDraft {
    let original: SharedLibraryQuery
    let context: String
    var query: SharedLibraryQuery
    init(query: SharedLibraryQuery, context: String) { original = query; self.query = query; self.context = context }
    func validated(current: SharedLibraryQuery, context: String) throws -> SharedLibraryQuery {
        guard current == original, context == self.context else { throw WorkflowIssue("The filter context changed. Reopen the filter editor.", code: "library.filterContextChanged") }
        try query.scope?.validate(); try query.properties?.validate(); try query.facts?.validate()
        return query
    }
}

struct SharedLibraryFilterEditor: View {
    @State private var tagSearch = ""
    @State private var advanced = false
    @State private var applyRequest = 0
    @State private var draft: SharedLibraryQueryDraft
    let store: SharedLibraryStore
    let items: [SharedLibraryItem]
    let context: SharedLibraryQueryContext
    let allowsScopeEditing: Bool
    let scopeTitle: String
    let current: () -> (SharedLibraryQuery, String)
    let apply: (SharedLibraryQuery) -> Void
    let close: () -> Void
    @State private var failure: String?
    @Environment(\.dLanguageStore) private var language
    init(query: SharedLibraryQuery, token: String, store: SharedLibraryStore, items: [SharedLibraryItem],
         context: SharedLibraryQueryContext, allowsScopeEditing: Bool = true, scopeTitle: String = "",
         current: @escaping () -> (SharedLibraryQuery, String), apply: @escaping (SharedLibraryQuery) -> Void, close: @escaping () -> Void) {
        _draft = State(initialValue: .init(query: query, context: token)); self.store = store; self.items = items
        self.context = context; self.allowsScopeEditing = allowsScopeEditing; self.scopeTitle = scopeTitle; self.current = current; self.apply = apply; self.close = close
    }
    private func t(_ key: String, _ zh: String = "", _ en: String = "") -> String { metadataText(language, key, zh, en) }
    var body: some View {
        SharedLibraryForm(primary: workflowText(language, "workflow.language.control.apply"),
                          cancelHelp: "QUERY-CANCEL", primaryHelp: "QUERY-APPLY",
                          cancel: close, submit: { applyRequest += 1 }) {
            Text(t("draftFilters")).workbenchSheetFont(WorkbenchDesign.Font.caption)
            if !scopeTitle.isEmpty { Text(scopeTitle).font(.subheadline) }
            if allowsScopeEditing { SharedLibraryScopeControls(query: $draft.query, items: items, context: context) }
            TextField(t("searchResults"), text: $draft.query.text)
            if !store.metadata.tags.isEmpty || !draft.query.allTagIDs.isEmpty || !draft.query.anyTagIDs.isEmpty {
                TextField(t("tagSearch"), text: $tagSearch)
                tagsGroup(t("allTags"), \.allTagIDs)
                tagsGroup(t("anyTags"), \.anyTagIDs)
            }
            group(t("kind"), SharedLibraryItemKind.allCases, \.kinds) { t("kind." + $0.rawValue) }
            group(t("roles"), Array(Set(items.map(\.role).filter { !$0.isEmpty })).sorted(), \.roles) { SharedLibraryRolePresentation.label($0, language: language) }
            group(t("inputs"), WorkflowDataKind.allCases, \.inputs) { WorkflowCanvasPresentation.kind($0, language: language) }
            group(t("outputs"), WorkflowDataKind.allCases, \.outputs) { WorkflowCanvasPresentation.kind($0, language: language) }
            group(t("content"), WorkflowDataKind.allCases, \.contentKinds) { WorkflowCanvasPresentation.kind($0, language: language) }
            group(t("readiness"), SharedLibraryReadiness.allCases, \.readiness) { workflowText(language, "baseline02.library.ready." + $0.rawValue, fallback: $0.rawValue) }
            group(t("compatibility"), SharedLibraryCompatibility.allCases, \.compatibility) { workflowText(language, "baseline02.library.compat." + $0.rawValue, fallback: $0.rawValue) }
            Button { advanced.toggle() } label: { Label(t("advancedPropertiesOnly"), systemImage: advanced ? "chevron.down" : "chevron.right") }
            SharedLibraryPropertyControls(query: $draft.query, items: items, context: context, allowsScopeEditing: false, onApply: {
                do { let live = current(); let value = try draft.validated(current: live.0, context: live.1); apply(value); close() }
                catch { failure = t("filterContextChanged") }
            }, onCancel: close, showsActions: false, showsFields: advanced, applyRequest: applyRequest, onValidationFailure: { failure = $0; advanced = true })
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .toggleStyle(WorkbenchCheckboxStyle())
        .environment(\.workbenchMenuContext, "filter:\(ObjectIdentifier(store)):\(draft.context)")
    }
    private func tagsGroup(_ title: String, _ path: WritableKeyPath<SharedLibraryQuery, Set<UUID>>) -> some View {
        DisclosureGroup(title + " (\(draft.query[keyPath: path].count))") {
            ForEach(draft.query[keyPath: path].sorted { $0.uuidString < $1.uuidString }, id: \.self) { id in
                Button { draft.query[keyPath: path].remove(id) } label: {
                    Label(store.metadata.tags[id]?.name ?? t("deletedTagCondition"), systemImage: "xmark.circle")
                }.buttonStyle(WorkbenchGlassButtonStyle(compact: true))
            }
            let matches = store.metadata.tags.values.filter { tagSearch.isEmpty || $0.name.localizedStandardContains(tagSearch) }
            if matches.isEmpty && draft.query[keyPath: path].isEmpty {
                Text(workflowText(language, "baseline02.library.empty")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            ForEach(matches.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { tag in
                Toggle(tag.name, isOn: Binding(get: { draft.query[keyPath: path].contains(tag.id) }, set: { included in
                    if included { draft.query[keyPath: path].insert(tag.id) } else { draft.query[keyPath: path].remove(tag.id) }
                }))
            }
        }
    }
    private func group<T: Hashable>(_ title: String, _ values: [T], _ path: WritableKeyPath<SharedLibraryQuery, Set<T>>, label: @escaping (T) -> String) -> some View {
        DisclosureGroup(title + " (\(draft.query[keyPath: path].count))") {
            if values.isEmpty { Text(workflowText(language, "baseline02.library.empty")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
            ForEach(values, id: \.self) { value in
                Toggle(label(value), isOn: Binding(get: { draft.query[keyPath: path].contains(value) }, set: { included in
                    if included { draft.query[keyPath: path].insert(value) } else { draft.query[keyPath: path].remove(value) }
                }))
            }
        }
    }
}

struct SharedLibrarySaveQueryRequest: Identifiable {
    let id = UUID()
    let query: SharedLibraryQuery
    let scopeTitle: String
    var tagTitles: [UUID: String] = [:]
}
struct SharedLibrarySaveQuerySheet: View {
    let request: SharedLibrarySaveQueryRequest
    let store: SharedLibraryStore
    @Environment(\.workbenchChildClose) private var closeGate
    let close: () -> Void
    @State private var name = ""
    @State private var failure: (any Error)?
    @Environment(\.dLanguageStore) private var language
    private func t(_ key: String, _ zh: String = "", _ en: String = "") -> String { metadataText(language, key, zh, en) }
    var body: some View {
        SharedLibraryForm(primary: t("save"), disabled: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          cancel: { if let closeGate { closeGate.requestClose() } else { close() } },
                          submit: {
            do { _ = try store.createSavedQuery(name: name, query: request.query); close() }
            catch { failure = error }
        }) {
            Text(request.scopeTitle).font(.callout)
            if let scope = request.query.scope { Text(SharedLibraryScopeSummary.readable(scope, text: t)).font(.callout) }
            Text(t("queryName"))
            TextField("", text: $name).textFieldStyle(WorkbenchGlassTextFieldStyle())
            VStack(alignment: .leading, spacing: 6) {
                if !request.query.text.isEmpty { Text(t("searchText") + request.query.text) }
                conditions(request.query.allTagIDs, title: t("allTags"))
                conditions(request.query.anyTagIDs, title: t("anyTags"))
                SharedLibraryQuerySummary(query: request.query)
                WorkflowTechnicalDetails(value: (try? String(data: JSONEncoder().encode(request.query), encoding: .utf8)) ?? "—")
            }
            Text(t("saveQueryImpact")).workbenchSheetFont(WorkbenchDesign.Font.caption)
            if let failure { Text(sharedLibraryErrorText(failure, language: language)).foregroundStyle(.red) }
        }
        .workbenchCloseProtection(isDirty: !name.isEmpty, save: { _ = try store.createSavedQuery(name: name, query: request.query) })
    }
    private func conditions(_ ids: Set<UUID>, title: String) -> some View {
        ForEach(WorkflowResultQueryState.tagConditions(ids, store: store, missingLabel: t("deletedTagCondition")), id: \.id) { item in Text(title + ": " + (request.tagTitles[item.id] ?? item.title)) }
    }
}

/// One exhaustive summary shared by the collapsed result filter and its save preview.
/// A read-only preview never pretends that an empty supplied index means missing data.
struct SharedLibraryQuerySummary: View {
    let query: SharedLibraryQuery
    var remove: ((SharedLibraryQuery) -> Void)? = nil
    @Environment(\.dLanguageStore) private var language
    private func t(_ key: String, _ zh: String = "", _ en: String = "") -> String { metadataText(language, key, zh, en) }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            dimensions(query.kinds, path: \.kinds, title: t("kind")) { workflowText(language, "baseline02.library.kind." + $0.rawValue, fallback: $0.rawValue) }
            dimensions(query.roles, path: \.roles, title: t("roles")) { SharedLibraryRolePresentation.label($0, language: language) }
            dimensions(query.inputs, path: \.inputs, title: t("inputs")) { WorkflowCanvasPresentation.kind($0, language: language) }
            dimensions(query.outputs, path: \.outputs, title: t("outputs")) { WorkflowCanvasPresentation.kind($0, language: language) }
            dimensions(query.contentKinds, path: \.contentKinds, title: t("content")) { WorkflowCanvasPresentation.kind($0, language: language) }
            dimensions(query.readiness, path: \.readiness, title: t("readiness")) { workflowText(language, "baseline02.library.ready." + $0.rawValue, fallback: $0.rawValue) }
            dimensions(query.compatibility, path: \.compatibility, title: t("compatibility")) { workflowText(language, "baseline02.library.compat." + $0.rawValue, fallback: $0.rawValue) }
            if remove == nil, let p = query.properties {
                if let value = p.favorite { Text(t("favorite") + ": " + (value ? t("yes") : t("no"))) }
                if let value = p.width { Text(t("width") + ": " + range(value)) }
                if let value = p.height { Text(t("height") + ": " + range(value)) }
                if let value = p.registeredAt { Text(t("registered") + ": " + (value.start?.formatted() ?? "…") + " – " + (value.end?.formatted() ?? "…")) }
                if let value = p.model { Text(t("model") + ": " + (value.kind == .localReference ? URL(fileURLWithPath: value.value).lastPathComponent : t("modelNameUnrecorded")) + " · " + (value.revision == nil ? t("allVersions") : t("exactRecordedVersion"))) }
                if p.directParent != nil { Text(t("recordedSource")) }
            }
        }.workbenchSheetFont(WorkbenchDesign.Font.caption)
    }
    private func range(_ value: SharedLibraryNumberRange) -> String { (value.minimum.map(String.init) ?? "…") + " – " + (value.maximum.map(String.init) ?? "…") + " px" }
    private func dimensions<T: Hashable>(_ values: Set<T>, path: WritableKeyPath<SharedLibraryQuery, Set<T>>, title: String, label: @escaping (T) -> String) -> some View {
        ForEach(Array(values).sorted { label($0) < label($1) }, id: \.self) { value in
            if let remove {
                Button { var next = query; next[keyPath: path].remove(value); remove(next) } label: { Label(title + ": " + label(value), systemImage: "xmark.circle") }.buttonStyle(WorkbenchGlassButtonStyle(compact: true))
            } else { Text(title + ": " + label(value)) }
        }
    }
}
