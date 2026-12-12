import AppKit
import DWorkbench
import SwiftUI

/// The native drag renderer captures this same plate at its measured sidebar size.
struct WorkflowMiniNodeLabel: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 16)).frame(width: 16)
                Text(title).font(.system(size: WorkbenchDesign.Font.body, weight: .semibold)).lineLimit(1)
            }
            Text(detail).font(.system(size: WorkbenchDesign.Font.caption)).foregroundStyle(palette.ink(0.55)).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

struct WorkflowMiniNodeAppearance: ViewModifier {
    let selected: Bool
    let focused: Bool
    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.workbenchKeyboardFocusVisible) private var focusVisible
    @State private var hovering = false
    @GestureState private var pressing = false
    func body(content: Content) -> some View {
        let palette = preferences.resolvedAppearance.palette(for: scheme)
        let shape = WorkbenchControlShape.rounded(12)
        content.padding(.horizontal, 10).frame(minHeight: 52)
            .background(palette.ink(hovering ? WorkbenchDesign.Ink.hover : selected ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block), in: shape)
            .overlay { shape.strokeBorder(focused && focusVisible ? palette.accentColor : palette.ink(WorkbenchDesign.Ink.divider), lineWidth: 1).allowsHitTesting(false) }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .simultaneousGesture(DragGesture(minimumDistance: 0).updating($pressing) { _, active, _ in active = true })
            .scaleEffect(pressing ? 0.98 : 1)
    }
}

/// Functions are executable routes, not descriptive recipe IDs or a model-kind cross product.
@MainActor enum SharedModelLibraryCard {
    static func descriptor(_ entry: SharedLibraryBrowserEntry) -> ModelNodeDescriptor? {
        ModelNodeCatalog.entries.first { $0.id == entry.item.key }
    }
    static func functions(_ entry: SharedLibraryBrowserEntry) -> [WorkflowOperationDefinition] {
        guard entry.item.kind == .model, case .operation(let primary, let modelID) = entry.selection, let modelID,
              WorkflowRegistry.standard.operation(primary)?.definition.modelKind != nil else { return [] }
        let additional = WorkflowModelRoutes.legacyTextOperations(identity: modelID)
        let ids = [primary] + additional.filter { $0 != primary }.sorted()
        return ids.compactMap { WorkflowRegistry.standard.operation($0)?.definition }
    }
    static func resolve(_ base: SharedLibraryBrowserEntry, function: String, current: [SharedLibraryBrowserEntry]) -> SharedLibraryBrowserEntry? {
        guard let value = current.first(where: { $0.id == base.id }), value.selection == base.selection,
              functions(value).contains(where: { $0.id == function }), case .operation(_, let model) = value.selection else { return nil }
        return .init(item: value.item, selection: .operation(id: function, modelID: model), facts: value.facts,
            activityID: value.id, legacyTags: value.legacyTags, legacyFailure: value.legacyFailure, metadataSnapshot: value.metadataSnapshot, catalogSelection: value.catalogSelection)
    }
    static func searchEntry(_ entry: SharedLibraryBrowserEntry, language: UILanguageStore?) -> SharedLibraryBrowserEntry {
        let functions = functions(entry)
        guard !functions.isEmpty else { return entry }
        let item = entry.item
        let search = SharedLibraryItem(key: item.key, title: item.title,
            detail: item.detail + "\n" + functions.map { WorkflowCanvasPresentation.operationTitle($0, language: language) }.joined(separator: "\n"),
            kind: item.kind, role: item.role, inputs: item.inputs, outputs: item.outputs, contentKind: item.contentKind,
            readiness: item.readiness, compatible: item.compatible, assetFacts: item.assetFacts, facts: item.facts)
        return .init(item: search, selection: entry.selection, facts: entry.facts, activityID: entry.id,
            legacyTags: entry.legacyTags, legacyFailure: entry.legacyFailure, metadataSnapshot: entry.metadataSnapshot, catalogSelection: entry.catalogSelection)
    }
}

/// One result set per browser owner. Exact entries and language revision invalidate;
/// no disk access, global cache, or repeated catalog tree sorting while hovering.
@MainActor final class SharedModelGroupCache {
    private var entries: [SharedLibraryBrowserEntry] = []
    private weak var language: UILanguageStore?
    private var languageRevision: UInt64?
    private var languageID: String?
    private var value: [WorkflowOperationTree] = []
    private(set) var builds = 0
    func tree(_ current: [SharedLibraryBrowserEntry], language: UILanguageStore?) -> [WorkflowOperationTree] {
        let revision = language?.presentationRevision, id = language?.effectiveLanguageIdentifier
        if current == entries, self.language === language, languageRevision == revision, languageID == id, builds > 0 { return value }
        entries = current; self.language = language; languageRevision = revision; languageID = id
        value = WorkflowOperationTree.make(current, models: true, language: language); builds += 1
        return value
    }
}

struct SharedModelVariantCard: View {
    let entry: SharedLibraryBrowserEntry
    let selected: Bool
    let focused: Bool
    let readiness: String
    let query: String
    var selectingQuickModel = false
    var canvasSidebar = false
    var currentModel = false
    var pickerTitle = ""
    var permitted: [WorkflowOperationDefinition]? = nil
    @Binding var expanded: Bool
    let choose: () -> Void
    let info: () -> Void
    let add: (String) -> Void
    let drag: (String) -> NSItemProvider
    let insertionIssue: (String) -> String?
    let prepare: () -> Void
    let prepareTitle: String?
    @Environment(\.dLanguageStore) private var language
    private var functions: [WorkflowOperationDefinition] { permitted ?? SharedModelLibraryCard.functions(entry) }
    private var shown: [WorkflowOperationDefinition] {
        if expanded { return functions }
        return functions.enumerated().filter { index, function in
            index < 3 || (!query.isEmpty && query.split(whereSeparator: \.isWhitespace).contains { WorkflowCanvasPresentation.operationTitle(function, language: language).localizedStandardContains(String($0)) })
        }.map(\.element)
    }
    private func t(_ key: String) -> String { workflowText(language, "modelLibrary.cards." + key) }
    var body: some View {
        if canvasSidebar { sidebarCard } else if selectingQuickModel { pickerCard } else { detailedCard }
    }

    private var pickerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Button {
                    if let first = functions.first, insertionIssue(first.id) == nil { add(first.id) }
                    else { info() }
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.item.title).font(.headline)
                        if currentModel {
                            Label(workflowText(language, "library.currentModel"), systemImage: "checkmark")
                                .foregroundStyle(Color.accentColor)
                        }
                        ModelSpecificationFields(descriptor: SharedModelLibraryCard.descriptor(entry), font: .caption)
                        Text(readiness).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block))
                Button(action: info) { Image(systemName: "info.circle") }
                    .buttonStyle(WorkbenchIconButtonStyle()).help(t("details")).accessibilityLabel(t("details"))
            }
            ForEach(functions, id: \.id) { function in
                HStack {
                    if functions.count > 1 { Text(WorkflowCanvasPresentation.operationTitle(function, language: language)).font(.callout) }
                    Spacer(minLength: 0)
                    Button(pickerTitle) { add(function.id) }
                        .buttonStyle(WorkbenchPrimaryButtonStyle()).disabled(insertionIssue(function.id) != nil)
                        .accessibilityIdentifier("use-model-" + entry.id + "-" + function.id)
                }
            }
            if let prepareTitle { Button(prepareTitle, action: prepare).buttonStyle(WorkbenchGlassButtonStyle(compact: true)) }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkbenchItemFeedback(selected: selected, focused: focused, shape: .rounded(12)))
            .accessibilityElement(children: .contain).accessibilityIdentifier("model-variant-card-" + entry.id)
    }
    private var detailedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 4) {
                Text(entry.item.title).font(.headline).lineLimit(2).help(entry.item.title)
                Spacer(minLength: 0)
                Button(action: info) { Image(systemName: "info.circle") }
                    .buttonStyle(WorkbenchIconButtonStyle()).help(t("details")).accessibilityLabel(t("details"))
            }
            ModelSpecificationFields(descriptor: SharedModelLibraryCard.descriptor(entry), font: .caption)
            if let descriptor = SharedModelLibraryCard.descriptor(entry) {
                Text(ModelNodeUILocalization.summary(descriptor, language: language)).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            Text(readiness).font(.caption).foregroundStyle(.secondary)
            ForEach(shown, id: \.id) { function in
                functionRow(function)
            }
            if functions.count > 3 {
                Button(t(expanded ? "fewer" : "more"), systemImage: expanded ? "chevron.up" : "chevron.down") { expanded.toggle() }.buttonStyle(WorkbenchGlassButtonStyle(compact: true))
            }
            if let prepareTitle { Button(prepareTitle, action: prepare).buttonStyle(WorkbenchGlassButtonStyle(compact: true)) }
            if case .unavailable(let reason) = entry.selection { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkbenchItemFeedback(selected: selected, focused: focused, shape: .rounded(12)))
            .onTapGesture(perform: choose)
            .accessibilityIdentifier("model-variant-card-" + entry.id)
    }
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    private func sidebarFont(_ size: CGFloat) -> Font {
        .system(size: size * CGFloat(displayPreferences.textPointSize) / WorkbenchDesign.Font.body)
    }
    private var sidebarCard: some View {
        let precision = SharedModelLibraryCard.descriptor(entry).map {
            ModelNodeUILocalization.owned($0.precision, language: language, arguments: $0.localizationArguments)
        }
        return VStack(alignment: .leading, spacing: 6) {
            if functions.isEmpty {
                Button(action: info) {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                        Text(entry.item.title).font(sidebarFont(WorkbenchDesign.Font.body))
                        Text(readiness).font(sidebarFont(WorkbenchDesign.Font.caption)).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.block)
                }.buttonStyle(WorkflowLibraryRowButtonStyle())
                    .modifier(WorkflowLibraryRowFeedback(selected: selected, focused: focused, tracksHover: false))
            }
            ForEach(shown, id: \.id) { definition in
                let title = WorkflowCanvasPresentation.operationTitle(definition, language: language)
                let issue = insertionIssue(definition.id)
                HStack(spacing: WorkbenchDesign.Space.segmentGap) {
                    Button { choose(); add(definition.id) } label: {
                        WorkflowMiniNodeLabel(symbol: "cube", title: title + " · " + entry.item.title,
                                              detail: precision?.isEmpty == false ? precision ?? readiness : readiness)
                    }.buttonStyle(WorkflowLibraryRowButtonStyle()).disabled(issue != nil).help(issue ?? primaryTitle + " · " + title)
                    Button(action: info) { Image(systemName: "info.circle") }
                        .buttonStyle(WorkbenchIconButtonStyle()).help(t("details")).accessibilityLabel(t("details"))
                }
                    .modifier(WorkflowMiniNodeAppearance(selected: selected, focused: focused))
                    .workflowNodeCardDrag { drag(definition.id) }
            }
            if functions.count > 3 {
                Button(t(expanded ? "fewer" : "more"), systemImage: expanded ? "chevron.up" : "chevron.down") { expanded.toggle() }
                    .buttonStyle(WorkbenchGlassButtonStyle(compact: true))
            }
            if let prepareTitle { Button(prepareTitle, action: prepare).buttonStyle(WorkbenchGlassButtonStyle(compact: true)) }
            if case .unavailable(let reason) = entry.selection { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }.accessibilityIdentifier("model-variant-card-" + entry.id)
    }
    private var primaryTitle: String { selectingQuickModel ? pickerTitle : t("add") }
    @ViewBuilder private func functionRow(_ definition: WorkflowOperationDefinition) -> some View {
        let title = WorkflowCanvasPresentation.operationTitle(definition, language: language)
        let reason = insertionIssue(definition.id)
        let row = HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout)
                Text(definition.inputs.map { WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: $0, input: true, language: language) }.joined(separator: ", ") + " → " + definition.outputs.map { WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: $0, input: false, language: language) }.joined(separator: ", "))
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button { add(definition.id) } label: { Image(systemName: selectingQuickModel ? "checkmark" : "plus") }
                .buttonStyle(WorkbenchIconButtonStyle()).disabled(reason != nil)
                .help(reason ?? primaryTitle + " · " + title).accessibilityLabel(primaryTitle + " · " + title)
        }.padding(.vertical, 4).contentShape(Rectangle())
        if selectingQuickModel { row } else { row.workflowLocalDrag { drag(definition.id) } }
    }
}
