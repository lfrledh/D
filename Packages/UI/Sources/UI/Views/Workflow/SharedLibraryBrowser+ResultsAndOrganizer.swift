import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

extension SharedLibraryBrowser {
    private var showsModelGroups: Bool {
        (canvasMode == .nodes && scope != .kind(.component)) || (canvasMode == nil && scope == .kind(.model))
    }

    private var hasNodeFilter: Bool {
        if query != .init() || (showsModelGroups && !selectingQuickModel && state.modelModality != nil) { return true }
        switch scope {
        case .folder, .tag, .saved: return true
        default: return false
        }
    }

    var results: some View {
        VStack(alignment: .leading, spacing: 12) {
            searchControls
            if showsModelGroups {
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
    func openTagEditor(activityIDs: Set<String>, add: Set<UUID> = [], remove: Set<UUID> = []) {
        let selected = SharedLibraryBrowserLogic.tagEditEntries(activityIDs, in: entries)
        tagRequest = .init(targets: selected.map(tagTarget), validations: selected.map(tagValidation), add: add, remove: remove)
    }
    func categoryTitle(_ type: WorkflowResourceCategory) -> String {
        type == .all ? type.libraryTitle(language) : type.title(language)
    }

    var scopeTitle: String {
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

    var searchMore: some View {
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

    var searchControls: some View {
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
    var searchFooter: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            switch visibleResult {
            case .failure:
                Text(metadataText(language, "countUnavailable"))
            case .success(let matches):
                let total = eligibleEntries.count
                let hidden = total - matches.count
                if canvasNodeList || showsModelGroups || canvasMode == .programs {
                    if hasNodeFilter {
                        let count = showsModelGroups ? visibleModels(in: matches).count : matches.count
                        Text(workflowText(language, "library.filter.found", arguments: ["count": String(count)]))
                        Button(workflowText(language, "close04.library.showAll"), action: showAll)
                            .accessibilityIdentifier("shared-library-show-all")
                    }
                } else if hidden > 0 {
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
            } catch { errorMessage = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
        }
    }
    private func editFolderMembership(_ values: [SharedLibraryBrowserEntry], validations: [() throws -> Void], folder: UUID, adding: Bool) {
        perform {
            let keys = try SharedLibraryBrowserLogic.validatedOrganizationKeys(values, validations: validations)
            if adding { try store.addMembers(keys, to: folder) } else { try store.removeMembers(keys, from: folder) }
        }
    }

    private var selectionCount: String { word("selected", "已选") + " \(validSelection.count)" }

    var bulkControls: some View {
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

    func assetSummary(_ entry: SharedLibraryBrowserEntry) -> some View {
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

    @ViewBuilder func entryRow(_ entry: SharedLibraryBrowserEntry, compact: Bool) -> some View {
        let addIssue = insertionIssue(entry)
        let content = HStack(alignment: .top, spacing: 7) {
            if entry.item.kind == .asset, let readPreview, entry.item.contentKind == .image || entry.item.contentKind == .video || entry.item.contentKind == .vector {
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
                    readiness: statusLabel(entry), kind: kindName(entry.item.kind)) {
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

    @ViewBuilder func assignedTagButtons(_ entry: SharedLibraryBrowserEntry) -> some View {
        if let ids = store.metadata.tagAssignments[entry.item.key], !ids.isEmpty {
                HStack {
                    ForEach(tags.filter { ids.contains($0.id) }) { tag in
                        Button(tag.name) { query.allTagIDs.insert(tag.id) }.buttonStyle(WorkbenchGlassButtonStyle(compact: true))
                            .help(metadataText(language, "tagFiltersOnly"))
                    }
                }.workbenchSheetFont(WorkbenchDesign.Font.caption).padding(.horizontal, 6)
        }
    }

    func selectForMenu(_ entry: SharedLibraryBrowserEntry) {
        guard contentVisible, visible.contains(where: { $0.id == entry.id && $0.selection == entry.selection }) else { return }
        if !selectedKeys.contains(entry.id) { selectedKeys = [entry.id] }
        focusedKey = entry.id
        entryKeyboardFocus = entry.id
    }

    func resourceActions(_ entry: SharedLibraryBrowserEntry) -> WorkbenchMenuRows {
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

    func details(_ entry: SharedLibraryBrowserEntry, showsName: Bool = true) -> some View {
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
                        } else { errorMessage = DIssue("sourceMissing", code: "metadata.panel.sourceMissing") }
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
                detailLine(word("readiness", "就绪状态"), pickerReason(entry) ?? statusLabel(entry))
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
            errorMessage = DIssue("relatedSaveScope", code: "metadata.panel.workspace.relatedSaveScope")
            return
        }
        do {
            let captured = try SharedLibraryBrowserLogic.queryForSaving(query, scope: scope, store: store)
            saveQueryRequest = .init(query: captured, scopeTitle: scopeTitle, tagTitles: Dictionary(uniqueKeysWithValues: captured.allTagIDs.union(captured.anyTagIDs).map { ($0, state.tagPresentation.title($0, tags: store.metadata.tags, missing: metadataText(language, "deletedTagCondition"))) }))
        } catch { errorMessage = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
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

    func submitSearch() {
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

    enum OrganizerTab: String, CaseIterable { case tags, folders, saved }

    var organizer: some View {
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
    @discardableResult func perform(_ body: () throws -> Void) -> Bool {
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
                    errorMessage = DIssue("folderNotSaved", code: "baseline02.library.folderNotSaved")
                case .conflictingKindScope:
                    errorMessage = DIssue("conflictingScope", code: "baseline02.library.conflictingScope")
                }
            } else {
                errorMessage = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")
            }
            return false
        }
    }
    func selectScope(_ value: SharedLibraryBrowserScope) {
        perform { try state.selectScope(value, using: store) }
    }
    func rejectFolderDrop() -> Bool {
        errorMessage = SharedLibraryBrowserLogic.invalidDrop
        return false
    }
    func acceptDrop(_ values: [String], action: (Set<String>) throws -> Void) -> Bool {
        guard let keys = SharedLibraryBrowserLogic.validatedDropKeys(values, entries: entries) else { return rejectFolderDrop() }
        do {
            try action(Set(entries.filter { keys.contains($0.id) }.map { $0.item.key }))
            state.reconcile(using: store)
            errorMessage = nil
            return true
        }
        catch { errorMessage = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed"); return false }
    }
    func dispatchFunction(_ action: SharedLibraryBrowserAction, entry: SharedLibraryBrowserEntry, function: String) {
        guard !pickerViewOnly(entry), modelFunctions(entry).contains(where: { $0.id == function }),
              let current = SharedModelLibraryCard.resolve(entry, function: function, current: entries),
              SharedLibraryBrowserLogic.allows(action, entry: current) else {
            errorMessage = DIssue("staleEntry", code: "baseline02.library.staleEntry"); return
        }
        if case .add = action {
            if let reason = insertionIssue(current) { errorMessage = SharedLibraryBrowserLogic.insertionFailure(for: current, controller: insertionController); return }; onAdd(current)
        } else if case .use = action { if needsDownload(current) { onPrepare(current) } else { onUse(current) } }
    }
    func dispatch(_ action: SharedLibraryBrowserAction, key: String) {
        guard let current = SharedLibraryBrowserLogic.currentEntry(
            key: key, entries: entries, action: action
        ) else {
            errorMessage = DIssue("staleEntry", code: "baseline02.library.staleEntry")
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
    func acceptCollectionDrop(_ values: [WorkflowCanvasTransfer], into target: SharedLibraryBrowserScope) -> Bool {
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
        if case .saved = target { errorMessage = DIssue("container.savedDrop", code: "container.savedDrop"); return true }
        if case .tag = target { errorMessage = DIssue("container.tagDrop", code: "container.tagDrop"); return true }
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
            } catch { if collectionNoticeIntent == requestID, insertionController === controller, controller.assetLibraryOwner == payload.owner { collectionNotice = error.localizedDescription; collectionNoticeCode = (error as? DIssue)?.code ?? "container.issue.collectionSavePending"; collectedLocation = nil } }
        }
        return true
    }
    func refreshCollectionFeedback() {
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
    func dragPreview(for key: String) -> some View {
        let selected = dragEntries(for: key)
        let valid = !selectedKeys.contains(key) || selected.count == validSelection.count
        return Label(valid ? (selected.count == 1 ? selected[0].item.title : workflowText(language, "container.selected") + " \(selected.count)") : workflowText(language, "container.hiddenSelection"), systemImage: "doc.on.doc")
            .font(.callout).lineLimit(2).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
    func dragProvider(for key: String) -> NSItemProvider {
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
                errorMessage = DIssue("container.hiddenSelection", code: "container.hiddenSelection")
                return NSItemProvider()
            }
            guard !selected.isEmpty, selected.count <= 64, selected.allSatisfy({ $0.item.assetFacts?.projectID == owner.projectID && $0.item.assetFacts?.instanceID == owner.instanceID }) else { return NSItemProvider() }
            // Capture when dragging starts, not when hover enters a destination.
            let capture = Task { @MainActor () throws -> Data in
                var items: [WorkflowLibraryDropItem] = []
                for entry in selected {
                    if let source = entry.collectionSource { items.append(.source(source)) }
                    else if let readPreview { items.append(.original(try await readPreview(entry).token)) }
                    else { throw DIssue(workflowText(language, "container.stale"), code: "container.stale") }
                }
                guard controller.assetLibraryOwner == owner else { throw DIssue(workflowText(language, "container.stale"), code: "container.stale") }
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
    func folderDepth(_ id: UUID) -> Int {
        var depth = 0
        var current = store.metadata.folders[id]?.parentID
        var seen: Set<UUID> = [id]
        while let parent = current, depth < 4, seen.insert(parent).inserted {
            depth += 1; current = store.metadata.folders[parent]?.parentID
        }
        return depth
    }
    func isCurrentChoice(_ entry: SharedLibraryBrowserEntry) -> Bool {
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
    func canAdd(_ entry: SharedLibraryBrowserEntry) -> Bool {
        SharedLibraryBrowserLogic.allows(.add, entry: entry) && insertionIssue(entry) == nil
    }
    func insertionIssue(_ entry: SharedLibraryBrowserEntry) -> String? {
        SharedLibraryBrowserLogic.insertionIssue(for: entry, controller: insertionController, language: language)
    }
    func canPreview(_ entry: SharedLibraryBrowserEntry) -> Bool {
        SharedLibraryBrowserLogic.allows(.preview, entry: entry)
    }
    func prepareLabel(for entry: SharedLibraryBrowserEntry) -> String {
        switch entry.item.readiness {
        case .unprepared: word("prepare", "准备")
        case .unknown: word("checkPreparation", "检查准备状态")
        case .unavailable, .unsupported, .available: word("prepareInfo", "查看准备信息")
        }
    }
    private func kindList(_ kinds: Set<WorkflowDataKind>) -> String {
        kinds.isEmpty ? word("none", "无") : kinds.map(dataName).sorted().joined(separator: " · ")
    }
    func icon(_ kind: SharedLibraryItemKind) -> String {
        switch kind {
        case .model: "cpu"
        case .component: "puzzlepiece"
        case .program: "chevron.left.forwardslash.chevron.right"
        case .tool: "wrench.and.screwdriver"
        case .asset: "photo.on.rectangle"
        }
    }
    func kindName(_ kind: SharedLibraryItemKind) -> String {
        switch kind {
        case .model: word("kind.model", "模型")
        case .component: word("kind.component", "组件")
        case .program: word("kind.program", "程序")
        case .tool: word("kind.tool", "工具")
        case .asset: CommonText.asset.text(language)
        }
    }
    func readinessName(_ readiness: SharedLibraryReadiness) -> String {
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
