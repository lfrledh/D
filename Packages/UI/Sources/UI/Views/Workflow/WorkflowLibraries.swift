import AppKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

/// Search labels describe registered capabilities; they are never parsed as execution rules.
struct WorkflowLibraryEntry: Identifiable {
    let id: String
    let operation: WorkflowOperationDefinition
    let model: WorkflowModelChoice?
    let title: String
    let detail: String
    let tagKey: String
    let systemTags: [String]
    var transfer: WorkflowCanvasTransfer { .operation(id: operation.id, modelID: model?.id) }
}

@MainActor enum WorkflowLibraryProjection {
    static func entries(controller: WorkflowController, language: UILanguageStore?) -> [WorkflowLibraryEntry] {
        func word(_ key: String, _ fallback: String) -> String { workflowText(language, "canvas.library." + key, fallback: fallback) }
        func kind(_ value: WorkflowModelKind) -> String {
            switch value { case .text: word("text", "文字"); case .image: word("image", "图像")
            case .music: word("audio", "音频"); case .video: word("video", "视频"); case .pitch: word("pitch", "音高") }
        }
        let profiles = (try? TextModelProfiles.registered()) ?? []
        return controller.registry.definitions.sorted { $0.id < $1.id }.flatMap { definition -> [WorkflowLibraryEntry] in
            guard WorkflowModelRoutes.offersOperation(definition.id) else { return [] }
            let title = WorkflowCanvasPresentation.operationTitle(definition, language: language)
            let detail = WorkflowCanvasPresentation.operationDetail(definition, language: language)
            var tags = [definition.modelKind == nil ? word("program", "程序") : word("model", "模型")]
            if let modality = definition.modelKind { tags.append(kind(modality)) }
            for portKind in (definition.inputs + definition.outputs).flatMap(\.kinds) {
                let label = WorkflowCanvasPresentation.kind(portKind, language: language)
                if !tags.contains(label) { tags.append(label) }
            }
            let base = WorkflowLibraryEntry(id: definition.id, operation: definition, model: nil,
                title: title, detail: detail, tagKey: "operation:" + definition.id, systemTags: tags)
            let compatible = controller.modelChoices.filter {
                $0.kind == definition.modelKind &&
                WorkflowModelRoutes.permitsSelection(operationID: definition.id, modelID: $0.id)
            }
            let models = compatible.map { (model: WorkflowModelChoice) -> WorkflowLibraryEntry in
                var facts = tags
                var key = "model:" + model.id
                let prefix = model.kind.rawValue + ":"
                if let descriptor = ModelNodeCatalog.entries.first(where: { prefix + $0.revision == model.id }) {
                    key = descriptor.id // Preserve the existing model-card tag key.
                    let display = ModelNodeUILocalization.display(descriptor, language: language)
                    facts += [display.engine, display.precision]
                    if KleinRegistration.all.contains(where: { $0.id == descriptor.id && $0.q8 }) { facts += ["4B", "q8"] }
                }
                if let profile = profiles.first(where: { model.id == "text:" + $0.revision }) {
                    facts.append("\(profile.quantizationBits)-bit")
                    if let size = TextModelProfiles.sizeTag(for: profile) { facts.append(size) }
                }
                return WorkflowLibraryEntry(id: definition.id + "/" + model.id, operation: definition, model: model,
                    title: ModelNodeUILocalization.choiceName(model, language: language), detail: title, tagKey: key, systemTags: facts)
            }
            return [base] + models
        }
    }
}

struct LibrarySearchField: View {
    @Binding var text: String
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        WorkbenchSearchField(label: workflowText(language, "baseline02.library.searchNow"), text: $text)
    }
}

@MainActor struct WorkflowNodeLibrary: View {
    let controller: WorkflowController
    let tagStore: ModelNodeTagStore
    @Environment(\.chatDisplayPreferences) private var preferences
    var metadata: SharedLibraryStore? = nil
    let onAdd: (WorkflowLibraryEntry) -> Void
    @Environment(\.dLanguageStore) private var language
    @State private var query = ""
    @State private var filters: Set<String> = []
    private func text(_ key: String, _ fallback: String) -> String { workflowText(language, "canvas.library." + key, fallback: fallback) }
    private func tags(_ entry: WorkflowLibraryEntry) -> [String] {
        guard let metadata else { return [] }
        let ids = metadata.metadata.tagAssignments[entry.tagKey] ?? []
        return metadata.metadata.tags.values.filter { ids.contains($0.id) }.map(\.name).sorted()
    }
    private var entries: [WorkflowLibraryEntry] { WorkflowLibraryProjection.entries(controller: controller, language: language) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(text("nodes", "节点库"), systemImage: "square.grid.2x2").workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
            LibrarySearchField(text: $query).textFieldStyle(WorkbenchGlassTextFieldStyle())
                .help(text("search", "搜索名称或标签")).accessibilityIdentifier("canvas-node-search")
            WorkflowLibraryFilters(tags: Array(Set(entries.flatMap { $0.systemTags + tags($0) })).sorted(), selected: $filters)
            Text(text("dragHint", "拖到画布，或点 ＋ 添加。双击节点编辑。"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            WorkbenchScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(entries.filter { LibrarySearch.matches(query: query, selectedTags: filters, title: $0.title,
                        detail: $0.detail, systemTags: $0.systemTags, userTags: tags($0)) }) { entry in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.title).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .medium).fixedSize(horizontal: false, vertical: true)
                                    Text(entry.detail).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).lineLimit(2).help(entry.detail)
                                    if let model = entry.model {
                                        ModelSpecificationFields(descriptor: SharedLibraryProjection.descriptor(for: model), font: .system(size: CGFloat(preferences.textPointSize)))
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Button { onAdd(entry) } label: { Image(systemName: "plus.circle") }
                                    .buttonStyle(WorkbenchGlassButtonStyle(compact: true)).disabled(!controller.canEditCanvas)
                                    .accessibilityLabel(text("add", "加入画布") + " " + entry.title)
                            }
                            Text((entry.systemTags + tags(entry)).joined(separator: " · ")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            LibraryTagButton(item: entry) { entry in
                                let legacy = SharedLibraryTagTarget.legacy(tagStore.readState(for: entry.tagKey))
                                if let metadata {
                                    SharedLibraryTagEditor(store: metadata, targets: [.init(key: entry.tagKey, title: entry.title, legacy: legacy.names, legacyFailure: legacy.failure)], validateTarget: WorkflowMetadataTarget.validation(controller: controller))
                                } else { Text(text("unavailableTags", "共享标签库不可用，旧记录只读保留。")).padding() }
                            }
                        }
                        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(.workbenchPrimary)
                        .background(.workbenchBlock, in: RoundedRectangle(cornerRadius: 8))
                        .workflowLocalDrag { entry.transfer.itemProvider() }
                        .help(entry.operation.id)
                        .accessibilityIdentifier("canvas-library-" + entry.id)
                    }
                }
            }
        }.padding(12).workbenchPanel(cornerRadius: 12)
    }
}

/// Use the actual tag action as the anchor and retain the item captured on click.
private struct LibraryTagButton<Item: Identifiable, Editor: View>: View {
    let item: Item
    @ViewBuilder let editor: (Item) -> Editor
    @State private var edited: Item?
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        WorkbenchActionRow(CommonText.editTags.text(language), icon: "tag") { edited = item }
            .workbenchPopover(item: $edited, title: workflowText(language, "childPanel.name.tags")) { target in
                editor(target)
            }
    }
}

struct WorkflowLibraryFilters: View {
    let tags: [String]
    @Binding var selected: Set<String>
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        HStack {
            WorkbenchMenu {
                WorkbenchMenuForEach(tags, id: \.self) { tag in
                    WorkbenchMenuToggle(tag, isOn: Binding(get: { selected.contains(tag) }, set: { if $0 { selected.insert(tag) } else { selected.remove(tag) } }))
                }
                WorkbenchMenuDivider()
                WorkbenchMenuAction(workflowText(language, "canvas.library.clear")) { selected = [] }.disabled(selected.isEmpty)
            } label: { Label(workflowText(language, "canvas.library.filter") + (selected.isEmpty ? "" : " (\(selected.count))"), systemImage: "line.3.horizontal.decrease") }
            if !selected.isEmpty {
                Button { selected = [] } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(WorkbenchGlassButtonStyle(compact: true)).accessibilityLabel(workflowText(language, "canvas.library.clear"))
            }
        }
        if !selected.isEmpty { Text(selected.sorted().joined(separator: " + ")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
    }
}

/// The actual editor keeps draft text on deletion/failure; successful addition alone clears it.
@MainActor struct WorkflowTagsEditor: View {
    let title: String
    let initial: [String]
    var corrupt = false
    let save: ([String]) async throws -> Void
    @State private var values: [String] = []
    @State private var draft = ""
    @State private var error: WorkflowIssue?
    @State private var busy = false
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
            Text(workflowText(language, "canvas.tags.note"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            if corrupt {
                Text(workflowText(language, "canvas.tags.corrupt")) .foregroundStyle(.orange)
            }
            WorkbenchScrollView {
                VStack(alignment: .leading) {
                    ForEach(values, id: \.self) { tag in
                        HStack {
                            Text(tag).textSelection(.enabled); Spacer()
                            Button { commit(values.filter { $0 != tag }, addition: false) } label: { Image(systemName: "minus.circle") }
                                .accessibilityLabel(workflowText(language, "canvas.tags.remove") + " " + tag)
                        }
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
            HStack {
                TextField(workflowText(language, "canvas.tags.new"), text: $draft)
                    .textFieldStyle(WorkbenchGlassTextFieldStyle()).onSubmit { commit(values + [draft], addition: true) }
                    .accessibilityIdentifier("canvas-tag-draft")
                Button(workflowText(language, "canvas.tags.add")) { commit(values + [draft], addition: true) }
            }
            if let error { Text(workbenchIssueSummary(error, language: language)).foregroundStyle(.red).workbenchSheetFont(WorkbenchDesign.Font.caption) }
        }.padding(16).disabled(busy || corrupt)
        .workbenchCloseProtection(isDirty: !draft.isEmpty, isSaving: busy)
        .onAppear { values = initial }
    }
    private func commit(_ proposed: [String], addition: Bool) {
        guard !busy, !corrupt else { return }
        do {
            let validated = try LibraryTags.validate(proposed)
            busy = true
            Task { @MainActor in
                defer { busy = false }
                do { try await save(validated); values = validated; if addition { draft = "" }; error = nil }
                catch { self.error = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
            }
        } catch { self.error = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    }
}

@MainActor struct WorkflowAssetLibrary: View {
    let controller: WorkflowController
    var metadata: SharedLibraryStore? = nil
    let onAdd: (UUID, UUID) -> Void
    let onImport: () -> Void
    let onDropFile: (URL) async -> Bool
    @State private var query = ""
    @State private var filters: Set<String> = []
    @State private var preview: WorkflowAssetReference?
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String, _ fallback: String) -> String { workflowText(language, "canvas.assets." + key, fallback: fallback) }
    private func systemTags(_ asset: ProjectAsset) -> [String] {
        [controller.libraryKind(of: asset).map { WorkflowCanvasPresentation.kind($0, language: language) } ?? asset.mediaType,
         asset.role == .original ? text("input", "投入素材") : text("generated", "生成结果")]
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(CommonText.projectAssetLibrary.text(language), systemImage: "photo.on.rectangle.angled").workbenchSheetFont(WorkbenchDesign.Font.body, weight: .semibold)
                Spacer()
                Button(action: onImport) { Image(systemName: "square.and.arrow.down") }
                    .buttonStyle(WorkbenchGlassButtonStyle(compact: true)).disabled(!controller.canEditCanvas)
                    .help(text("import", "导入素材")) .accessibilityIdentifier("canvas-import-asset")
            }
            LibrarySearchField(text: $query).textFieldStyle(WorkbenchGlassTextFieldStyle())
                .help(text("search", "搜索素材或标签")).accessibilityIdentifier("canvas-asset-search")
            WorkflowLibraryFilters(tags: Array(Set(controller.availableAssets.flatMap { systemTags($0) + tags($0) })).sorted(), selected: $filters)
            Text(text("hint", "拖到画布创建输入，或拖到已有素材节点。")) .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            WorkbenchScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(controller.availableAssets.filter { LibrarySearch.matches(query: query, selectedTags: filters,
                        title: $0.name, detail: $0.note, systemTags: systemTags($0), userTags: tags($0)) }) { asset in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: icon(asset)).foregroundStyle(.workbenchDetail)
                                Text(asset.name).workbenchSheetFont(WorkbenchDesign.Font.body, weight: .medium).lineLimit(2).help(asset.name)
                                Spacer(minLength: 0)
                            }
                            Text((systemTags(asset) + tags(asset)).joined(separator: " · ")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            WorkbenchActionRow(text("add", "加入画布"), icon: "plus", opens: false) {
                                if let project = controller.projectID { onAdd(project, asset.id) }
                            }.disabled(!controller.canEditCanvas)
                            if let ref = controller.assetReferences[asset.id] {
                                WorkbenchActionRow(workflowText(language, "close04.panel.opens", arguments: ["name": text("preview", "查看")]), icon: "eye") {
                                    if ref.kind == .audio || ref.kind == .video { controller.mediaPreviewReference = ref }
                                    else { preview = ref }
                                }
                            }
                            LibraryTagButton(item: asset) { asset in
                                if let metadata, let project = controller.projectID {
                                    SharedLibraryTagEditor(store: metadata, targets: [.init(key: "asset:" + project.uuidString + ":" + asset.id.uuidString, title: asset.name, legacy: asset.tags)], validateTarget: WorkflowMetadataTarget.validation(controller: controller, assetID: asset.id))
                                } else { Text(text("unavailableTags", "共享标签库不可用，旧记录只读保留。")).padding() }
                            }.accessibilityLabel(text("tags", "编辑资产标签"))
                        }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(.workbenchPrimary)
                        .background(.workbenchBlock, in: RoundedRectangle(cornerRadius: 8))
                        .workflowLocalDrag { WorkflowCanvasTransfer.asset(projectID: controller.projectID ?? UUID(), assetID: asset.id).itemProvider() }
                        .accessibilityIdentifier("canvas-asset-" + asset.id.uuidString)
                    }
                    if controller.availableAssets.isEmpty {
                        Text(text("empty", "导入文件或运行节点后，素材会出现在这里。"))
                            .workbenchSheetFont(WorkbenchDesign.Font.body).foregroundStyle(.workbenchDetail).padding(.vertical)
                    }
                }
            }
        }.padding(12).workbenchPanel(cornerRadius: 12)
        .mediaDrop() { providers, _ in
            guard providers.count == 1, let provider = providers.first,
                  !provider.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier),
                  controller.canEditCanvas else { return false }
            let owner = controller.assetLibraryOwner
            do {
                if let reads = try QuickDropFileRead.beginImages(providers) {
                    Task { @MainActor in
                        do {
                            let files = try await QuickDropFileRead.consume(reads) {
                                controller.assetLibraryOwner == owner && controller.canEditCanvas
                            }
                            defer { withExtendedLifetime(files) {} }
                            guard files.count == 1, let file = files.first else { return }
                            _ = await onDropFile(file.url)
                        } catch {
                            guard !Task.isCancelled, controller.assetLibraryOwner == owner else { return }
                            controller.reportIssue(.init(presenting: error, fallbackCode: "rc.image.unreadable"))
                        }
                    }
                    return true
                }
            } catch { controller.reportIssue(.init(presenting: error, fallbackCode: "rc.image.unreadable")); return false }
            let read = WorkflowCanvasTransfer.beginDataRead(provider, type: .fileURL)
            Task { @MainActor in
                do {
                    let bytes = try await WorkflowCanvasTransfer.consumeDataRead(read)
                    guard controller.assetLibraryOwner == owner, controller.canEditCanvas else { return }
                    guard let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
                    _ = await onDropFile(url)
                } catch {
                    guard !Task.isCancelled, controller.assetLibraryOwner == owner, controller.canEditCanvas else { return }
                    controller.reportIssue(WorkflowIssue(presenting: error, fallbackCode: "container.issue.actionFailed"))
                }
            }
            return true
        }
        .workbenchSheet(item: $preview, title: previewTitle, size: .media) { reference in
            WorkflowAssetPreview(controller: controller, reference: reference, expandedMedia: true)
        }
    }
    private var previewTitle: String {
        controller.availableAssets.first { $0.id == preview?.assetID }?.name
            ?? workflowText(language, "childPanel.name.preview")
    }
    private func tags(_ asset: ProjectAsset) -> [String] {
        guard let metadata, let project = controller.projectID else { return [] }
        let key = "asset:" + project.uuidString + ":" + asset.id.uuidString
        let ids = metadata.metadata.tagAssignments[key] ?? []
        return metadata.metadata.tags.values.filter { ids.contains($0.id) }.map(\.name).sorted()
    }
    private func icon(_ asset: ProjectAsset) -> String {
        switch controller.libraryKind(of: asset) {
        case .image: "photo"; case .audio: "waveform"; case .video: "film"; case .text: "doc.text"; default: "doc"
        }
    }
}
