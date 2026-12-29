import AppKit
import DInference
import DWorkbench
import SwiftUI


/// Report inventory facts without granting permission to run. A stale explicit
/// installation must never be replaced by a different file with the same profile.
@MainActor
enum SidebarModelStatus {
    static func label(checking: Bool, identity: String, preferred: ModelID?,
                      inventory: ModelLibrarySnapshot?, language: UILanguageStore?) -> String? {
        if checking { return workflowText(language, "modelManagement.checkingNow") }
        guard let inventory else { return nil }
        let matches = inventory.runnableResources(identity: identity)
        if let preferred {
            guard matches.contains(where: { $0.record.id == preferred }) else { return nil }
        } else if matches.count != 1 { return nil }
        return [workflowText(language, "modelManagement.files.verified"),
                workflowText(language, "modelManagement.registration.registered")].joined(separator: " · ")
    }
}

/// A comparison with the catalog's ordinary execution estimate only. This never
/// approves a run or withdraws a user's already installed low-memory option.
struct PickerModelFacts {
    let bytes: UInt64?
    let estimate: UInt64?
    let downloading: Int?
    let notDownloaded: Bool

    static func noLocalFiles(catalogID: String?, inventory: ModelLibrarySnapshot?) -> Bool {
        guard let catalogID, let inventory,
              inventory.rootURL == nil || inventory.connectedRootID != nil else { return false }
        // A lost grant, a partial download and an offline original still have records.
        return !inventory.records.contains { $0.catalogID == catalogID }
            && !inventory.resources.contains { $0.record.catalogID == catalogID && $0.control.fileState != .deleted }
            && !inventory.downloads.contains { $0.catalogID == catalogID && $0.state.isActive }
    }
    let installed: Bool
    let hasFiles: Bool
    var viewOnly: Bool { rank == 3 || downloading != nil }
    var rank: Int { Self.rank(installed: installed, estimate: hasFiles && !installed ? nil : estimate, physical: ProcessInfo.processInfo.physicalMemory) }
    static func rank(installed: Bool, estimate: UInt64?, physical: UInt64) -> Int {
        if installed { return 0 }
        guard let estimate, estimate > 0 else { return 2 }
        return estimate <= physical ? 1 : 3
    }

    @MainActor init(entry: SharedLibraryBrowserEntry, inventory: ModelLibrarySnapshot?) {
        var catalog: ModelCatalogEntry?
        var files = false
        var installedBytes: UInt64?
        var progress: Int?
        if let inventory, case .operation(let operation, let id?) = entry.selection {
            catalog = ModelLibraryModel.nodeDownloadEntry(operationID: operation, identity: id, catalog: inventory.catalog)
            let matches = inventory.runnableResources(identity: id)
            files = !matches.isEmpty
            // Local-only prepared models have no download size. Never choose an
            // arbitrary installation or substitute another precision's size.
            if matches.count == 1 { installedBytes = matches[0].record.totalBytes }
            if let catalog {
                let matched = ModelLibraryModel.acquisitionResources(catalog, snapshot: inventory)
                if let row = matched.first(where: { resource in
                    inventory.downloads.contains { $0.resourceID == resource.id && $0.state == .downloading }
                }), catalog.totalBytes > 0 {
                    progress = Int(min(100, Double(row.record.downloadedBytes) / Double(catalog.totalBytes) * 100))
                }
            }
        }
        bytes = installedBytes.flatMap { $0 > 0 ? $0 : nil } ?? catalog?.totalBytes
        estimate = catalog?.imageProfile?.estimatedPeakBytes ?? (catalog?.workflowProfileID == WorkflowModelRoutes.fluxDev
            ? try? ImageExecutionCapability.flux2Dev.estimatedPeakBytes(width: 512, height: 512) : nil)
        installed = entry.item.readiness == .available
        notDownloaded = !files && !installed && Self.noLocalFiles(catalogID: catalog?.id, inventory: inventory)
        hasFiles = files
        downloading = progress
    }

    @MainActor func subtitle(_ language: UILanguageStore?, includeSize: Bool = true) -> String {
        var elements: [String] = []
        if includeSize, let bytes, bytes > 0 { elements.append(ModelLibraryModel.formatBytes(bytes)) }
        if let estimate, estimate > 0 {
            let fits = estimate <= ProcessInfo.processInfo.physicalMemory
            if fits { elements.append(workflowText(language, "start.picker.fits")) }
            else if !installed && !hasFiles {
                elements.append(workflowText(language, "start.picker.memory", arguments: ["size": ModelLibraryModel.formatBytes(estimate)]))
            }
        }
        return elements.joined(separator: " · ")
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
        let additional = WorkflowModelRoutes.additionalOperations(identity: modelID)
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
    private var inventory: ModelLibrarySnapshot?
    private var languageRevision: UInt64?
    private var languageID: String?
    private var value: [WorkflowOperationTree] = []
    private(set) var builds = 0
    func tree(_ current: [SharedLibraryBrowserEntry], language: UILanguageStore?, inventory: ModelLibrarySnapshot? = nil) -> [WorkflowOperationTree] {
        let revision = language?.presentationRevision, id = language?.effectiveLanguageIdentifier
        if current == entries, inventory == self.inventory, self.language === language, languageRevision == revision, languageID == id, builds > 0 { return value }
        entries = current; self.language = language; languageRevision = revision; languageID = id
        self.inventory = inventory
        value = WorkflowOperationTree.make(current, models: true, language: language, inventory: inventory); builds += 1
        return value
    }
}

extension WorkbenchCommandScope {
    // A confirmation can cover a picker in the same NSWindow. Observe the
    // mounted panel stack without changing selection, focus or button actions.
    var permitsModelCardHover: Bool {
        guard let window, let sourceView, sourceView.window === window else { return false }
        return WorkbenchChildPanels.permitsCommands(from: sourceView, on: window)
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
    var unavailable: String?
    var pickerTitle = ""
    var facts: PickerModelFacts?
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

    private var pickerStatus: String {
        var parts: [String] = []
        if currentModel { parts.append(workflowText(language, "library.currentModel")) }
        if let unavailable {
            parts.append(unavailable)
        } else if let percent = facts?.downloading {
            parts.append(workflowText(language, "start.picker.downloading", arguments: ["percent": String(percent)]))
        } else if facts?.installed == true {
            parts.append(workflowText(language, "start.picker.ready"))
        } else if facts?.notDownloaded == true {
            parts.append(workflowText(language, "start.picker.notDownloaded"))
        } else {
            parts.append(readiness)
        }
        if let hint = facts?.subtitle(language, includeSize: false), !hint.isEmpty { parts.append(hint) }
        return parts.joined(separator: " · ")
    }

    private var pickerCard: some View {
        let viewOnly = (currentModel && functions.isEmpty) || unavailable != nil || facts?.viewOnly == true
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.block) {
            HStack(spacing: WorkbenchDesign.Space.gap) {
                if currentModel {
                    Image(systemName: "checkmark").foregroundStyle(.workbenchPrimary).accessibilityHidden(true)
                }
                Button {
                    if !viewOnly, let first = functions.first, insertionIssue(first.id) == nil { add(first.id) }
                    else { info() }
                } label: {
                    ModelSummaryRow(name: entry.item.title, descriptor: SharedModelLibraryCard.descriptor(entry),
                                    fallbackPurpose: entry.item.detail, bytes: facts?.bytes, status: pickerStatus,
                                    selected: selected, showsUnknownSize: false)
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: 0))
                if !viewOnly, !currentModel, functions.count == 1, let function = functions.first {
                    Button(pickerTitle) { add(function.id) }
                        .buttonStyle(WorkbenchGlassButtonStyle(compact: true))
                        .disabled(insertionIssue(function.id) != nil)
                        .accessibilityIdentifier("use-model-" + entry.id + "-" + function.id)
                }
                if viewOnly && !currentModel && unavailable == nil {
                    Button(action: info) { Image(systemName: "eye") }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .help(workflowText(language, "canvas.assets.preview"))
                        .accessibilityLabel(workflowText(language, "canvas.assets.preview"))
                }
                Button(action: info) { Image(systemName: "info.circle") }
                    .buttonStyle(WorkbenchIconButtonStyle()).help(t("details")).accessibilityLabel(t("details"))
                if !viewOnly { preparationMenu }
            }
            if !viewOnly && (currentModel || functions.count > 1) {
                ForEach(functions, id: \.id) { function in
                    WorkbenchActionRow(WorkflowCanvasPresentation.operationTitle(function, language: language),
                                       icon: "arrow.right", value: pickerTitle, opens: false) { add(function.id) }
                        .disabled(insertionIssue(function.id) != nil)
                        .accessibilityIdentifier("use-model-" + entry.id + "-" + function.id)
                }
            }
        }.padding(WorkbenchDesign.Space.inset).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkbenchItemFeedback(selected: selected, focused: focused, shape: .block))
            .accessibilityElement(children: .contain).accessibilityIdentifier("model-variant-card-" + entry.id)
    }

    @ViewBuilder private var preparationMenu: some View {
        if let prepareTitle {
            WorkbenchMenu(prepareTitle, keyboardFocusable: true) {
                WorkbenchMenuAction(prepareTitle, action: prepare)
            } label: { Image(systemName: "ellipsis") }
                .buttonStyle(WorkbenchIconButtonStyle()).help(prepareTitle).accessibilityLabel(prepareTitle)
        }
    }

    private var detailedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: WorkbenchDesign.Space.gap) {
                ModelSummaryRow(name: entry.item.title, descriptor: SharedModelLibraryCard.descriptor(entry),
                                fallbackPurpose: entry.item.detail, bytes: facts?.bytes, status: readiness, selected: selected)
                Button(action: info) { Image(systemName: "info.circle") }
                    .buttonStyle(WorkbenchIconButtonStyle()).help(t("details")).accessibilityLabel(t("details"))
                preparationMenu
            }
            ModelSpecificationFields(descriptor: SharedModelLibraryCard.descriptor(entry), font: nil).workbenchSheetFont(WorkbenchDesign.Font.caption)
            ForEach(shown, id: \.id) { function in
                functionRow(function)
            }
            if functions.count > 3 {
                WorkbenchActionRow(t(expanded ? "fewer" : "more"), icon: expanded ? "chevron.up" : "chevron.down", opens: false) { expanded.toggle() }
            }
            if case .unavailable(let reason) = entry.selection { Text(reason).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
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
        let caption = ModelNodeUILocalization.caption(entry.item.title, precision: precision)
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
            if functions.isEmpty {
                Button(action: info) {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                        Text(entry.item.title).font(sidebarFont(WorkbenchDesign.Font.body)).fontWeight(selected ? .semibold : .regular)
                        if prepareTitle == nil { Text(readiness).font(sidebarFont(WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail) }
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
                        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                            Text(title).font(sidebarFont(WorkbenchDesign.Font.body)).fontWeight(selected ? .semibold : .regular)
                            Text(caption).font(sidebarFont(WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(WorkflowLibraryRowButtonStyle()).disabled(issue != nil).help(issue ?? primaryTitle + " · " + title)
                    Button(action: info) { Image(systemName: "info.circle") }
                        .buttonStyle(WorkbenchIconButtonStyle()).help(t("details")).accessibilityLabel(t("details"))
                }.padding(.vertical, WorkbenchDesign.Space.block).padding(.horizontal, WorkbenchDesign.Space.contentInset)
                    .modifier(WorkflowLibraryRowFeedback(selected: selected, focused: focused, tracksHover: false))
                    .workflowLocalDrag { drag(definition.id) }
            }
            if functions.count > 3 {
                WorkbenchActionRow(t(expanded ? "fewer" : "more"), icon: expanded ? "chevron.up" : "chevron.down", opens: false) { expanded.toggle() }
            }
            // An available model has no preparation action. Keep its installation
            // status visible once, independently of that menu.
            if prepareTitle != nil || (!functions.isEmpty && !readiness.isEmpty) {
                HStack(spacing: WorkbenchDesign.Space.gap) {
                    Text(readiness).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        .accessibilityIdentifier("model-sidebar-status-" + entry.id)
                    Spacer(minLength: 0)
                    if prepareTitle != nil { preparationMenu }
                }.padding(.horizontal, WorkbenchDesign.Space.contentInset)
            }
            if case .unavailable(let reason) = entry.selection { Text(reason).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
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
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button { add(definition.id) } label: { Image(systemName: selectingQuickModel ? "checkmark" : "plus") }
                .buttonStyle(WorkbenchIconButtonStyle()).disabled(reason != nil)
                .help(reason ?? primaryTitle + " · " + title).accessibilityLabel(primaryTitle + " · " + title)
        }.padding(.vertical, 4).contentShape(Rectangle())
        if selectingQuickModel { row } else { row.workflowLocalDrag { drag(definition.id) } }
    }
}
