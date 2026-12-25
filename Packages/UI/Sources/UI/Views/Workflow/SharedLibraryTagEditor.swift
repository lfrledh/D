import DWorkbench
import Observation
import SwiftUI

struct SharedLibraryTagTarget: Identifiable {
    let key: String
    let title: String
    var legacy: [String] = []
    var legacyFailure: String? = nil
    var activityID: String? = nil
    var contentKind: WorkflowDataKind? = nil
    var inputs: Set<WorkflowDataKind> = []
    var outputs: Set<WorkflowDataKind> = []
    var id: String { activityID ?? key }
    var isRuntime: Bool { WorkflowValueIdentity.isStorageKey(key) }
    static func legacy(_ state: ModelNodeTagReadState) -> (names: [String], failure: String?) {
        switch state {
        case .valid(let names): (names, nil)
        case .missing: ([], nil)
        case .corrupt: ([], "Legacy tags are damaged")
        }
    }
}

/// Shared live canonical values; only an explicit editor owns a draft.
struct SharedLibraryTagSection: View {
    let store: SharedLibraryStore?
    let target: SharedLibraryTagTarget
    var validateTarget: () throws -> Void
    @State private var editing = false
    @Environment(\.dLanguageStore) private var language
    private func text(_ key: String, _ fallback: String) -> String { workflowText(language, "metadata.tags." + key, fallback: fallback) }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            SharedLibrarySystemTags(target: target)
            Text(text("title", "组织标签")).font(.subheadline.weight(.semibold))
            if let store {
                let ids = store.metadata.tagAssignments[target.key] ?? []
                Text(store.metadata.tags.values.filter { ids.contains($0.id) }.map(\.name).sorted().joined(separator: " · ").nilIfEmpty ?? text("none", "无共享标签"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                if !store.metadata.importedLegacyKeys.contains(target.key), !target.legacy.isEmpty {
                    Text(text("legacy", "旧标签（尚未整合）") + ": " + target.legacy.joined(separator: " · ")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if target.legacyFailure != nil { Text(workflowText(language, "metadata.tags.legacyCorrupt")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.orange) }
                WorkbenchActionRow(text("edit", "编辑标签…"), icon: "tag") { editing = true }
                    .accessibilityIdentifier("organization-tags-edit")
                    .workbenchSheet(isPresented: $editing, title: workflowText(language, "canvas.library.editTags"), size: .form) { SharedLibraryTagEditor(store: store, targets: [target], validateTarget: validateTarget) }
            } else { Text(text("unavailable", "共享标签库不可用；未写入旧标签存储。")) .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
        }
    }
}

struct SharedLibraryTagEditor: View {
    let store: SharedLibraryStore
    @State private var targets: [SharedLibraryTagTarget]
    @State private var baseline: SharedLibraryTagEditBaseline
    @State private var validateTarget: () throws -> Void
    @State private var add: Set<UUID>
    @State private var remove: Set<UUID>
    @State private var selectedLegacy: [String: Set<Int>]
    @State private var name = ""
    @State private var names: [String] = []
    @State private var error: (any Error)?
    @State private var invalidName = false
    @WorkbenchDismiss private var dismiss
    @Environment(\.metadataEditorLifecycle) private var lifecycle
    @Environment(\.dLanguageStore) private var language

    init(store: SharedLibraryStore, targets: [SharedLibraryTagTarget], add: Set<UUID> = [], remove: Set<UUID> = [], validateTarget: @escaping () throws -> Void) {
        self.store = store
        _targets = State(initialValue: targets)
        _baseline = State(initialValue: .init(keys: Set(targets.map(\.key)), metadata: store.metadata))
        _validateTarget = State(initialValue: validateTarget)
        _add = State(initialValue: add); _remove = State(initialValue: remove)
        // Empty assignments cannot prove that legacy names were never deliberately removed.
        // Start unselected and retain each explicitly selected instance's source independently.
        _selectedLegacy = State(initialValue: [:])
    }
    private func text(_ key: String, _ fallback: String) -> String { workflowText(language, "metadata.tags." + key, fallback: fallback) }
    private var orderedTags: [SharedLibraryTag] { baseline.tags.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    var body: some View {
        let integrated = baseline.integratedKeys.isSuperset(of: Set(targets.filter { !$0.isRuntime }.map(\.key)))
        let blocked = targets.isEmpty || targets.contains { $0.legacyFailure != nil && !baseline.integratedKeys.contains($0.key) } || !name.isEmpty
        SharedLibraryForm(primary: integrated ? text("saveOnly", "保存标签") : text("save", "确认整合并保存标签"),
                          disabled: blocked, cancelTitle: text("cancel", "取消"), cancel: { dismiss() }, submit: {
            do { try saveDraft(); $dismiss() }
            catch { self.error = error }
        }) {
            let titles = targets.map(\.title).joined(separator: " · ")
            Text(titles).lineLimit(3).help(titles)
            if targets.contains(where: { !$0.isRuntime }) { Text(text("storage", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
            if targets.contains(where: \.isRuntime) { Text(text("runtimeStorage", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail) }
            ForEach(targets) { SharedLibrarySystemTags(target: $0) }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(orderedTags) { tag in
                    let count = baseline.assignments.values.filter { $0.contains(tag.id) }.count
                    Toggle(tag.name + (count > 0 && count < baseline.assignments.count ? " (\(count)/\(baseline.assignments.count))" : ""), isOn: Binding(get: {
                        add.contains(tag.id) || (!remove.contains(tag.id) && count == baseline.assignments.count)
                    }, set: { included in
                        if included { add.insert(tag.id); remove.remove(tag.id) }
                        else { remove.insert(tag.id); add.remove(tag.id) }
                    }))
                }
                ForEach(targets.filter { !baseline.integratedKeys.contains($0.key) }) { target in
                    if !target.legacy.isEmpty {
                        Text(target.title + " · " + text("legacy", "旧标签（尚未整合）")).font(.subheadline)
                        Text(text("chooseLegacy", "只整合下方勾选的旧标签；未选内容保留在原记录中。存在共享改动时默认不合并。")) .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        ForEach(target.legacy.indices, id: \.self) { index in
                            Toggle(target.legacy[index], isOn: Binding(get: { selectedLegacy[target.id]?.contains(index) == true }, set: { value in
                                if value { selectedLegacy[target.id, default: []].insert(index) }
                                else { selectedLegacy[target.id]?.remove(index) }
                            }))
                        }
                    }
                    if target.legacyFailure != nil { Text(workflowText(language, "metadata.tags.legacyCorrupt")).foregroundStyle(.orange) }
                }
                ForEach(names.indices, id: \.self) { index in
                    HStack {
                        Text(names[index])
                        Button { names.remove(at: index) } label: { Image(systemName: "minus.circle") }
                            .help(workflowText(language, "metadata.tags.removePending"))
                            .accessibilityLabel(workflowText(language, "metadata.tags.removePending"))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                TextField(text("new", "创建标签并添加到这些对象"), text: $name).textFieldStyle(WorkbenchGlassTextFieldStyle())
                Button(text("stage", "加入待保存")) {
                    let next = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !next.isEmpty, next.count <= 32 else { invalidName = true; return }
                    invalidName = false
                    if !names.contains(where: { $0.utf8.elementsEqual(next.utf8) }) { names.append(next) }
                    name = ""
                }
            }
            if invalidName { Text(text("invalidName", "")).foregroundStyle(.red).workbenchSheetFont(WorkbenchDesign.Font.caption) }
            if let error { SharedLibraryIssueText(error: error).foregroundStyle(.red).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled) }
        }
        .toggleStyle(WorkbenchCheckboxStyle())
        .interactiveDismissDisabled()
        .workbenchCloseProtection(isDirty: !add.isEmpty || !remove.isEmpty || !names.isEmpty || !name.isEmpty || selectedLegacy.values.contains(where: { !$0.isEmpty }), save: { try saveDraft() })
        .onAppear { lifecycle.begin() }.onDisappear { lifecycle.end() }
    }
    private func saveDraft() throws {
        try validateTarget()
        guard name.isEmpty else { throw WorkflowIssue(text("invalidName", ""), code: "metadata.tags.invalidName") }
        let keys = Set(targets.filter { !$0.isRuntime }.map(\.key)).subtracting(baseline.integratedKeys)
        var legacy: [String: [String]] = [:]
        for target in targets where keys.contains(target.key) {
            for index in target.legacy.indices where selectedLegacy[target.id]?.contains(index) == true {
                let value = target.legacy[index]
                if !legacy[target.key, default: []].contains(where: { $0.utf8.elementsEqual(value.utf8) }) { legacy[target.key, default: []].append(value) }
            }
        }
        try store.editOrganizationTags(expected: baseline, add: add, remove: remove, createNames: names,
            selectedLegacyNames: legacy, confirmIntegration: keys)
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

struct WorkflowAssetOrganization: View {
    let controller: WorkflowController
    let reference: WorkflowAssetReference
    let metadata: SharedLibraryStore?
    @State private var expanded = false
    @Environment(\.dLanguageStore) private var language
    var onQuery: ((SharedLibraryPropertyQuery) -> Void)? = nil
    var onEdit: ((AssetAnnotationRequest) -> Void)? = nil
    var body: some View {
        DisclosureGroup(metadataText(language, "resultInformation") + " · " + (controller.availableAssets.first(where: { $0.id == reference.assetID })?.name ?? metadataText(language, "unnamedResult")), isExpanded: $expanded) {
            if expanded { WorkflowAssetMetadataHost(controller: controller, reference: reference, metadata: metadata, onQuery: onQuery, onEdit: onEdit) }
        }
    }
}

@MainActor @Observable final class AssetMetadataLoadState {
    private(set) var snapshot: ProjectAssetMetadataSnapshot?
    private(set) var failure: WorkflowIssue?
    private(set) var identity: WorkflowAssetPreviewState.Identity?
    private var generation: UUID?
    func invalidate() { generation = nil; identity = nil; snapshot = nil; failure = nil }
    func load(identity: WorkflowAssetPreviewState.Identity, read: () async throws -> ProjectAssetMetadataSnapshot) async {
        guard !Task.isCancelled else { return }
        let generation = UUID(); self.generation = generation; if self.identity != identity { snapshot = nil }
        self.identity = identity; failure = nil
        do {
            let value = try await read()
            guard !Task.isCancelled, self.generation == generation, self.identity == identity else { return }
            snapshot = value
        } catch {
            guard !Task.isCancelled, self.generation == generation, self.identity == identity else { return }
            failure = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }
}

struct WorkflowAssetMetadataHost: View {
    let controller: WorkflowController
    let reference: WorkflowAssetReference
    let metadata: SharedLibraryStore?
    var onQuery: ((SharedLibraryPropertyQuery) -> Void)? = nil
    var onEdit: ((AssetAnnotationRequest) -> Void)? = nil
    @State private var state = AssetMetadataLoadState()
    @State private var source: WorkflowAssetReference?
    @Environment(\.dLanguageStore) private var language
    private struct ReadIdentity: Hashable { let target: WorkflowAssetPreviewState.Identity; let revision: UInt64 }
    private var target: WorkflowAssetReference { source ?? reference }
    private var identity: WorkflowAssetPreviewState.Identity { .init(controller: controller, reference: target) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if source != nil { Button(metadataText(language, "backResult")) { source = nil } }
            if state.identity == identity, let failure = state.failure {
                Text(workbenchIssueSummary(failure, language: language)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.orange)
            }
            if state.identity == identity, let snapshot = state.snapshot {
                SharedAssetMetadataPanel(snapshot: snapshot, library: metadata,
                    validate: WorkflowMetadataTarget.validation(controller: controller, assetID: target.assetID),
                    save: { baseline, name, note, favorite in
                        try await controller.saveAssetAnnotations(expected: baseline, name: name, note: note, isFavorite: favorite)
                        await reload()
                    }, onQuery: onQuery, onOpenSource: { parent in source = parent }, onEdit: onEdit)
            } else if state.failure == nil { ProgressView() }
        }
        .task(id: ReadIdentity(target: identity, revision: controller.displayAssetGeneration)) { await reload() }
        .onDisappear { state.invalidate() }
    }
    private func reload() async {
        let requested = target, expected = identity
        await state.load(identity: expected) {
            let value = try await controller.services.store.assetMetadataSnapshot(id: requested.assetID, reference: requested)
            guard controller.canReadLibraryMetadata, controller.projectInstanceID == value.instanceID else { throw WorkflowIssue("Metadata owner closed", code: "metadata.failure.ownerClosed") }
            return value
        }
    }
}

@MainActor enum WorkflowMetadataTarget {
    static func validation(controller: WorkflowController, assetID: UUID? = nil) -> () throws -> Void {
        let project = controller.projectID, instance = controller.projectInstanceID
        return {
            guard controller.canReadLibraryMetadata, controller.projectID == project,
                  controller.projectInstanceID == instance,
                  assetID.map({ id in controller.availableAssets.contains { $0.id == id } }) ?? true else {
                throw WorkflowIssue("The current project or selected content has changed. These changes have not been saved.", code: "metadata.error.targetUnavailable")
            }
            guard controller.canEditLibraryMetadata else {
                throw WorkflowIssue("Metadata editing is temporarily busy.", code: "container.issue.busy")
            }
        }
    }
}

/// Facts are derived from the same entry as browsing; user tags never change them.
private struct SharedLibrarySystemTags: View {
    let target: SharedLibraryTagTarget
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        if target.contentKind != nil || !target.inputs.isEmpty || !target.outputs.isEmpty {
            DisclosureGroup(workflowText(language, "metadata.tags.systemFacts")) {
                if let kind = target.contentKind { Text(WorkflowCanvasPresentation.kind(kind, language: language)) }
                if !target.inputs.isEmpty { row("metadata.tags.inputs", target.inputs) }
                if !target.outputs.isEmpty { row("metadata.tags.outputs", target.outputs) }
            }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).textSelection(.enabled)
        }
    }
    private func row(_ key: String, _ kinds: Set<WorkflowDataKind>) -> some View {
        Text(workflowText(language, key) + ": " + kinds.sorted { $0.rawValue < $1.rawValue }
            .map { WorkflowCanvasPresentation.kind($0, language: language) }.joined(separator: " · "))
    }
}

struct SharedLibraryIssueText: View {
    let error: any Error
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        if let issue = WorkflowIssue.presentation(for: error), let code = issue.code {
            WorkbenchIssueText(raw: issue.localizedDescription, key: code, arguments: issue.arguments ?? [:])
        } else { Text(sharedLibraryErrorText(error, language: language)) }
    }
}
