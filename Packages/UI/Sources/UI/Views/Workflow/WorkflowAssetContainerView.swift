import AppKit
import DWorkbench
import SwiftUI
import Observation
import UniformTypeIdentifiers

@MainActor struct ContainerItem: Identifiable {
    let id: String
    let itemID: String
    let value: WorkflowValue?
    var record: WorkflowPlanCallRecord?
    let source: WorkflowLibrarySource?
    let failure: String?
    let ordinal: Int
    var failureCode: String? = nil
    var failureArguments: [String: String]? = nil
    var runtimeAnnotationKey: String? = nil
    var concept: String? = nil
    var producer: WorkflowNode? = nil
    var consumers: [WorkflowConsumerMatch] = []

    mutating func captureAnnotationKey(owner: WorkflowAssetLibraryOwner?) {
        guard let owner, let value, value.asset == nil, case .runtime(let runtime) = source else { return }
        runtimeAnnotationKey = try? runtime.annotationIdentity(owner: owner, value: value).storageKey
    }
    func displayName(assets: [ProjectAsset], metadata: SharedLibraryMetadata?, fallback: String) -> String {
        if let reference = value?.asset, let asset = assets.first(where: { $0.id == reference.assetID }) { return asset.name }
        if let runtimeAnnotationKey, let name = metadata?.runtimeAnnotations[runtimeAnnotationKey]?.name, !name.isEmpty { return name }
        return fallback
    }
    func exactProducer(in runs: [WorkflowRun]) -> WorkflowNode? {
        guard case .runtime(let source) = source,
              let run = runs.first(where: { $0.id == source.call.address.runID }), let checkpoint = run.planCheckpoint,
              let current = checkpoint.records.first(where: { $0.id == source.call.stepID && $0.address == source.call.address }) else { return nil }
        if source.input != true { return current.step.node }
        var bindings: [WorkflowPlanInput] = []
        func visit(_ plan: WorkflowPlan) {
            for step in plan.steps {
                if step.id == current.step.node.id { bindings += step.inputs.filter { $0.port == source.port } }
                switch step.kind {
                case .call: break
                case .branch(_, let yes, let no): visit(yes); visit(no)
                case .map(let body, _), .loop(let body, _, _, _), .invoke(_, let body): visit(body)
                }
            }
        }
        visit(checkpoint.plan)
        guard bindings.count == 1, let binding = bindings.first else { return nil }
        let address = WorkflowExecutionAddress(runID: run.id, path: Array(current.address.path.dropLast()) + [.node(binding.sourceNode)])
        guard let producer = checkpoint.records.first(where: { $0.address == address }),
              let output = producer.step.outputs[binding.sourcePort], output == current.step.inputs[source.port] else { return nil }
        return producer.step.node
    }
}

/// A retained canvas can be attached to an already open window without
/// receiving a new SwiftUI appearance. Reconcile its rows on native update,
/// after the current render, and discard superseded or detached callbacks.
private struct ContainerRefresh: NSViewRepresentable {
    let identity: ContainerRefreshIdentity
    let refresh: @MainActor () -> Void

    @MainActor final class Coordinator {
        var requested: ContainerRefreshIdentity?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.requested != identity else { return }
        coordinator.requested = identity
        DispatchQueue.main.async { [weak coordinator, identity, refresh] in
            guard coordinator?.requested == identity else { return }
            refresh()
        }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.requested = nil
    }
}

private struct ContainerRefreshIdentity: Equatable {
    let presentation: ObjectIdentifier
    let owner: WorkflowAssetLibraryOwner?
    let graph: UUID?
    let path: [WorkflowBodyLocation]
    let node: WorkflowNode
    let forcedStep: UUID?
    let revisions: [UInt64]
    let language: String?
    let languageRevision: UInt64?
    let readable: Bool
}

/// One projection per shared card/expanded owner. Exact values are compared;
/// this never substitutes for the controller's fresh write/execute validation.
struct ContainerProjectionIdentity: Equatable {
    let owner: WorkflowAssetLibraryOwner?
    let node: WorkflowNode
    let scope: WorkflowContainerScope?
    let runs: [WorkflowRun]
    let plans: [WorkflowPlan]
    let tools: [WorkflowToolDefinition]
    let language: String?
    let languageRevision: UInt64?
    static func dependencies(snapshot: WorkflowContainerSnapshot?, sources: [WorkflowLibrarySource], runs: [WorkflowRun]) -> [WorkflowRun] {
        let sourceIDs = sources.compactMap { source -> UUID? in
            if case .runtime(let ref) = source { return ref.call.address.runID }; return nil
        }
        let ids = Set(sourceIDs).union(snapshot?.runs.map(\.id) ?? [])
        return runs.filter { ids.contains($0.id) }
    }
    static func withoutDrafts(_ run: WorkflowRun) -> WorkflowRun {
        var result = run
        if result.planCheckpoint != nil {
            for i in result.planCheckpoint!.records.indices { result.planCheckpoint!.records[i].step.containerSelectionDraft = nil }
        }
        for i in result.steps.indices { result.steps[i].containerSelectionDraft = nil }
        return result
    }
}

@MainActor @Observable final class WorkflowContainerPresentation {
    var showCollectionSettings = false
    var ruleDraft: WorkflowCollectionRuleDraft?
    var scopes: [WorkflowContainerScope] = []
    var selectedScope: WorkflowContainerScope?
    var snapshot: WorkflowContainerSnapshot?
    var previewSelection = Set<String>()
    var staticSourceRows: [ContainerItem] = []
    var currentItem: String?
    var repetitions = 1
    var seedStrategy: WorkflowBatchSeedStrategy = .fixed
    var error: DIssue?
    var rejectAll = false
    var cache = WorkflowLibraryPreviewCache()
    var rows: [ContainerItem] = []
    fileprivate var projectedIdentity: ContainerProjectionIdentity?
    var playback = WorkflowContainerPlayback()
    var collectionLocation: WorkflowLibraryContext?
    var collecting = false
    var savedSelection: [String] = []
    var expanded = false
    static func submissionSnapshot(displayed: WorkflowContainerSnapshot, fresh: WorkflowContainerSnapshot) throws -> WorkflowContainerSnapshot {
        guard displayed.projectID == fresh.projectID, displayed.instanceID == fresh.instanceID,
              displayed.scope == fresh.scope, displayed.stage == fresh.stage, displayed.calls == fresh.calls,
              displayed.runs.map(ContainerProjectionIdentity.withoutDrafts) == fresh.runs.map(ContainerProjectionIdentity.withoutDrafts) else {
            throw DIssue("The displayed container changed before submission.", code: "container.issue.targetChanged")
        }
        // Only another call's independent draft may have changed. Controller
        // still receives and independently validates a complete exact snapshot.
        return fresh
    }
    static func hasUndecidedFilter(_ calls: [WorkflowPlanCallRecord]) -> Bool {
        calls.contains { $0.step.node.operationID == WorkflowAssetContainer.filterID && $0.step.status == .waiting && $0.step.decision == nil }
    }
    static func continuationEnded(_ submission: WorkflowContainerSubmission?, stages: [WorkflowBatchStage]) -> Bool {
        guard let id = submission?.nextStageID, let stage = stages.first(where: { $0.id == id }) else { return false }
        return [.finished, .cancelled].contains(stage.state)
    }
}

/// The card and historical waiting entries share the same captured call decisions.
/// Only bounded presentation state lives here; accepted values remain in the archive.
@MainActor struct WorkflowAssetContainerView: View {
    let controller: WorkflowController
    @State private var presentation: WorkflowContainerPresentation
    @Environment(\.workflowContainerNavigation) private var navigation
    @Environment(\.workbenchContentVisible) private var contentVisible
    let node: WorkflowNode
    var forcedStepID: UUID? = nil
    var scale: CGFloat = 1
    var height: CGFloat = 270
    private var compactNode: Bool
    private var settingsOnly = false
    private var hostsCandidateDetails = true
    private var nodeChrome: ((WorkbenchMenuRows, AnyView) -> AnyView)?
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var colorScheme
    private var palette: WorkbenchPalette { displayPreferences.resolvedAppearance.palette(for: colorScheme) }
    private func cardCaption(_ weight: Font.Weight = .regular) -> Font {
        .system(size: WorkbenchDesign.Font.caption * scale * CGFloat(displayPreferences.textPointSize) / WorkbenchDesign.Font.body, weight: weight)
    }
    private let expandedPresentation: Bool
    private let focusedReview: Bool
    private var fitsPanel: Bool { expandedPresentation || focusedReview }
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workflowViewerModel) private var model
    @Environment(\.workflowContainerLibrary) private var library
    private var showCollectionSettings: Bool { get { presentation.showCollectionSettings } nonmutating set { presentation.showCollectionSettings = newValue } }
    private var scopes: [WorkflowContainerScope] { get { presentation.scopes } nonmutating set { presentation.scopes = newValue } }
    private var selectedScope: WorkflowContainerScope? { get { presentation.selectedScope } nonmutating set { presentation.selectedScope = newValue } }
    private var snapshot: WorkflowContainerSnapshot? { get { presentation.snapshot } nonmutating set { presentation.snapshot = newValue } }
    private var previewSelection: Set<String> { get { presentation.previewSelection } nonmutating set { presentation.previewSelection = newValue } }
    private var staticSourceRows: [ContainerItem] { get { presentation.staticSourceRows } nonmutating set { presentation.staticSourceRows = newValue } }
    private var currentItem: String? { get { presentation.currentItem } nonmutating set { presentation.currentItem = newValue } }
    private var repetitions: Int { get { presentation.repetitions } nonmutating set { presentation.repetitions = newValue } }
    private var seedStrategy: WorkflowBatchSeedStrategy { get { presentation.seedStrategy } nonmutating set { presentation.seedStrategy = newValue } }
    private var error: DIssue? { get { presentation.error } nonmutating set { presentation.error = newValue } }
    private var rejectAll: Bool { get { presentation.rejectAll } nonmutating set { presentation.rejectAll = newValue } }
    private var cache: WorkflowLibraryPreviewCache { get { presentation.cache } nonmutating set { presentation.cache = newValue } }
    init(controller: WorkflowController, node: WorkflowNode, forcedStepID: UUID? = nil, scale: CGFloat = 1, height: CGFloat = 270, presentation: WorkflowContainerPresentation? = nil, expandedPresentation: Bool = false, compactNode: Bool = false, focusedReview: Bool = false) {
        self.controller = controller; self.node = node; self.forcedStepID = forcedStepID; self.scale = scale; self.height = height
        self._presentation = State(initialValue: presentation ?? WorkflowContainerPresentation())
        self.expandedPresentation = expandedPresentation
        self.focusedReview = focusedReview
        self.compactNode = compactNode
    }
    /// The installed view supplies language, library and navigation to its command closures.
    func providingNodeChrome(hostsDetails: Bool = true, _ build: @escaping (WorkbenchMenuRows, AnyView) -> AnyView) -> Self {
        var copy = self
        copy.nodeChrome = build
        copy.hostsCandidateDetails = hostsDetails
        return copy
    }

    var filterSettings: Self {
        var copy = self
        copy.settingsOnly = true
        return copy
    }

    private var displayTitle: String {
        let peers: [WorkflowNode]
        if let forcedStepID,
           let records = controller.runs.first(where: { $0.planCheckpoint?.records.contains(where: { $0.id == forcedStepID }) == true })?.planCheckpoint?.records,
           let record = records.first(where: { $0.id == forcedStepID }) {
            let bodyPath = record.address.path.dropLast()
            var seen = Set<UUID>()
            peers = records.filter { $0.address.path.dropLast() == bodyPath && seen.insert($0.step.node.id).inserted }.map(\.step.node)
        } else if forcedStepID == nil { peers = controller.graph?.nodes ?? [node] }
        else { peers = [node] }
        return WorkflowHumanPresentation.name(node, in: peers, language: language)
    }
    var enlargeControl: some View {
        Button { presentation.expanded = true } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 16 * scale)).frame(width: 28 * scale, height: 28 * scale)
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).accessibilityLabel(t("enlarge")).help(t("enlarge.help")).workflowNodeControl(node.id)
    }
    // The two container nodes that accept a collection rule also own the Candidates submenu.
    // Static source containers keep their existing actions directly in the node menu.
    private var projectAsset: Bool { node.assetReference != nil ||
        (WorkflowAssetContainer.isContainer(node.operationID) && !supportsCandidateCollection &&
         node.operationID != WorkflowAssetContainer.sourceID) }
    private var savedLocation: WorkflowLibraryContext? {
        guard let location = presentation.collectionLocation, location.isCurrent(in: controller),
              case .sources(let sources) = location.source, !sources.isEmpty,
              sources.allSatisfy({ controller.isCollected($0) }) else { return nil }
        return location
    }
    private var selectionSaved: Bool {
        presentation.savedSelection == chosen.map(\.id) &&
            savedLocation?.source == .sources(transferSources(chosen))
    }
    private var supportsCandidateCollection: Bool {
        [WorkflowAssetContainer.filterID, WorkflowAssetContainer.previewID].contains(node.operationID)
    }

    @WorkbenchMenuBuilder private var nodeMenuSection: WorkbenchMenuRows {
        if supportsCandidateCollection {
            WorkbenchSubmenu(CommonText.candidates.text(language), id: "node.candidates") { candidateActions }
        } else { candidateActions }
    }

    @WorkbenchMenuBuilder private var candidateActions: WorkbenchMenuRows {
        if supportsCandidateCollection && !expandedPresentation && forcedStepID == nil {
            WorkbenchMenuAction(workflowText(language, "workflow.node.candidateDetails")) { presentation.expanded = true }
            WorkbenchMenuDivider()
        }
        if supportsCandidateCollection {
            WorkbenchMenuAction(t("selectAll")) { selectAll() }.disabled(review && !mutable)
        }
        if !projectAsset { WorkbenchMenuAction(t("invert")) { selectAll(invert: true) }.disabled(review && !mutable) }
        if supportsCandidateCollection {
            WorkbenchMenuAction(t("clear")) { selectAll(clear: true) }.disabled(review && !mutable)
        }
        WorkbenchMenuDivider()
        if supportsCandidateCollection {
            WorkbenchMenuAction(CommonText.saveSelectedToProjectAssetLibrary.text(language)) { collect(chosen) }
                .disabled(chosen.isEmpty || presentation.collecting || selectionSaved).help(t("library.add.help"))
        }
        if !projectAsset { WorkbenchMenuAction(CommonText.saveAllToProjectAssetLibrary.text(language)) { collect(rows) }.disabled(rows.isEmpty || presentation.collecting) }
        WorkbenchMenuAction(CommonText.showInProjectAssetLibrary.text(language)) { showInLibrary(chosen.isEmpty ? rows : chosen) }.disabled(rows.isEmpty || navigation == nil)
        if let item = rows.first(where: { $0.id == currentItem }), let call = sourceCall(item) {
            WorkbenchMenuAction(CommonText.showSourceOnCanvas.text(language)) { navigation?.source(call) }
        }
        WorkbenchMenuDivider()
        if supportsCandidateCollection {
            WorkbenchMenuAction(t("collectionSettings")) {
                guard let target = controller.canvasInsertionTarget(),
                      let current = controller.graph?.nodes.first(where: { $0.id == node.id }) else { error = .init("Container target changed.", code: "container.stale"); return }
                presentation.ruleDraft = WorkflowCollectionRuleDraft(controller: controller, node: current, target: target, tagStore: library)
                showCollectionSettings = true
            }
        }
        if review {
            WorkbenchMenuDivider()
            WorkbenchMenuAction(t("rejectAll"), role: .destructive) { rejectAll = true }.disabled(!canDecide)
        }
    }

    private func t(_ key: String, _ arguments: [String: String] = [:]) -> String { workflowText(language, "container." + key, arguments: arguments) }
    private var review: Bool { node.operationID == WorkflowAssetContainer.filterID }
    private var submission: WorkflowContainerSubmission? {
        controller.containerSubmissions.first { $0.scope == selectedScope }
    }
    private var rows: [ContainerItem] { get { presentation.rows } nonmutating set { presentation.rows = newValue } }
    private func projectedRows() -> [ContainerItem] {
        if let snapshot, node.assetReference == nil && node.operationID != WorkflowAssetContainer.sourceID {
            return snapshot.calls.enumerated().flatMap { ordinal, record -> [ContainerItem] in
                let value = record.step.inputs["input"] ?? record.step.outputs["output"]
                guard let value else { return [] }
                let isInput = record.step.node.operationID == WorkflowAssetContainer.filterID
                let projected = (try? WorkflowRuntimeAssetSource.projectedItems(call: .init(address: record.address, stepID: record.id), port: isInput ? "input" : "output", value: value, input: isInput)) ?? []
                return projected.map { item, runtime in
                    let validSource = isInput || record.step.outputs["output"] == value
                    return .init(id: record.id.uuidString + ":" + item.id, itemID: item.id, value: item.value, record: record,
                        source: item.value?.asset.map(WorkflowLibrarySource.asset) ?? (validSource ? .runtime(runtime) : nil), failure: item.failure, ordinal: ordinal + 1, failureCode: item.failureCode, failureArguments: item.failureArguments)
                }
            }
        }
        if node.librarySources != nil { return staticSourceRows }
        let values: [WorkflowDataItem]
        if let reference = node.assetReference { values = [.init(id: reference.assetID.uuidString, value: .asset(reference))] }
        else if let value = node.dataConfiguration?.value { values = [.init(id: "value", value: value)] }
        else if let items = node.dataConfiguration?.items { values = items }
        else { values = [] }
        return values.enumerated().map { index, item in
            let value = WorkflowValue.data(item.value)
            return .init(id: item.id, itemID: item.id, value: value, record: nil, source: value.asset.map(WorkflowLibrarySource.asset), failure: nil, ordinal: index + 1)
        }
    }
    private func selected(_ item: ContainerItem) -> Bool {
        guard review, let step = item.record?.step else { return previewSelection.contains(item.id) }
        return (step.decision?.selectedItemIDs ?? step.containerSelectionDraft ?? []).contains(item.itemID)
    }
    private var chosen: [ContainerItem] { rows.filter(selected) }
    private var audioRows: Bool { !rows.isEmpty && rows.allSatisfy { $0.value?.kind == .audio } }
    private var grid: Bool { !rows.isEmpty && rows.allSatisfy { [WorkflowDataKind.image, .video].contains($0.value?.kind ?? .receipt) } }
    private var mutable: Bool { review && submission == nil && snapshot.map { WorkflowContainerPresentation.hasUndecidedFilter($0.calls) } == true }
    var body: some View {
        if settingsOnly {
            if review, submission == nil { batchControls }
        } else if let nodeChrome {
            if hostsCandidateDetails {
                nodeChrome(nodeMenuSection, AnyView(enlargeControl))
                    .workbenchSheet(isPresented: $presentation.expanded, title: displayTitle, size: .browse) {
                        WorkflowAssetContainerView(controller: controller, node: node, forcedStepID: forcedStepID,
                            presentation: presentation, expandedPresentation: true)
                    }
            } else {
                nodeChrome(nodeMenuSection, AnyView(EmptyView()))
            }
        } else {
            VStack(spacing: 0) {
                if expandedPresentation || forcedStepID != nil {
                    HStack {
                        if !fitsPanel { Text(displayTitle).font(.headline) }
                        Spacer()
                        WorkbenchMenu { candidateActions } label: {
                            Image(systemName: "ellipsis").frame(minWidth: WorkbenchDesign.Height.control, minHeight: WorkbenchDesign.Height.control)
                        }
                            .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).accessibilityLabel(t("more"))
                    }.padding([.top, .horizontal], 12)
                }
                content
            }
        }
    }
    private var settingsPresented: Binding<Bool> {
        Binding(get: { presentation.showCollectionSettings && presentation.expanded == expandedPresentation },
                set: { if !$0 { presentation.showCollectionSettings = false } })
    }
    private var rejectionPresented: Binding<Bool> {
        Binding(get: { presentation.rejectAll && presentation.expanded == expandedPresentation },
                set: { if !$0 { presentation.rejectAll = false } })
    }
    @ViewBuilder private var containerSummary: some View {
        HStack(spacing: 6 * scale) {
            Text(t(review ? "manual" : "preview")).foregroundStyle(.workbenchDetail)
            if !scopes.isEmpty {
                WorkbenchMenu {
                    WorkbenchMenuForEach(Array(scopes.enumerated()), id: \.element.key) { index, scope in
                        WorkbenchMenuAction(batchTitle(scope)) { selectedScope = scope; refresh() }
                    }
                } label: {
                    Text(batchTitle(selectedScope)).lineLimit(2).help(batchTitle(selectedScope))
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover)).workflowNodeControl(node.id)
            }
            Spacer(minLength: 0)
            Text(arrivalSummary).monospacedDigit().lineLimit(2).help(arrivalSummary)

        }
        if let otherWaitingCall {
            Text(t(submission != nil && !controller.hasPendingSaves ? "otherGates.saved" : "otherGates.pending")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            Button(t("otherGates")) { navigation?.source(otherWaitingCall) }.workflowNodeControl(node.id).workbenchSheetFont(WorkbenchDesign.Font.caption)
                .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
        }
        if let snapshot, !snapshot.collectionComplete { Text(t("collecting")).foregroundStyle(.workbenchDetail) }
        if controller.collectionRequests.contains(where: { !$0.completed && $0.error != nil }) {
            if let request = controller.collectionRequests.first(where: { !$0.completed && $0.error != nil }), let raw = request.error {
                WorkbenchIssueText(raw: raw, key: request.errorCode, arguments: request.errorArguments ?? [:]).foregroundStyle(.red)
            }
            Button(t("retryCollection")) { Task { await retryCollection() } }.workflowNodeControl(node.id)
        }
        if let error { WorkbenchIssueText(raw: error.reason, key: error.code, arguments: error.arguments ?? [:]).foregroundStyle(.red) }
    }

    @ViewBuilder private var selectionControls: some View {
        HStack(spacing: WorkbenchDesign.Space.block * scale) {
            Button(t("selectAll")) { selectAll() }.workflowNodeControl(node.id).disabled(review && !mutable)
            Button(t("clear")) { selectAll(clear: true) }.workflowNodeControl(node.id).disabled(review && !mutable)
            Spacer(minLength: 0)
            Text(t("selected") + " \(chosen.count)").monospacedDigit().workflowLocalDrag { provider(chosen) } preview: { dragPreview(chosen) }.workflowNodeControl(node.id)
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
        if review, submission == nil { batchControls }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            if !fitsPanel { containerSummary }
            WorkbenchScrollView {
                if fitsPanel {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.gap) {
                        containerSummary
                        if !projectAsset { selectionControls }
                    }.padding(.bottom, WorkbenchDesign.Space.gap)
                }
                if compactNode && audioRows {
                    LazyVStack(spacing: 8 * scale) {
                        ForEach(rows) { row($0, tile: true, single: rows.count == 1) }
                    }
                } else if compactNode && review {
                    let visual = grid
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: WorkbenchDesign.Space.iconLabelGap * scale), count: visual ? (rows.count == 1 ? 1 : 2) : WorkbenchDesign.Workflow.candidateColumns), spacing: WorkbenchDesign.Space.iconLabelGap * scale) {
                        ForEach(rows) { item in square(item, crop: visual && rows.count > 1).workflowNodeControl(node.id) }
                        if rows.isEmpty {
                            ForEach(0..<3, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block * scale).fill(palette.ink(WorkbenchDesign.Ink.block))
                                    .aspectRatio(1, contentMode: .fit).accessibilityHidden(true)
                            }
                        }
                    }
                    if rows.isEmpty { Text(t("empty")).foregroundStyle(palette.secondaryColor) }
                } else if rows.isEmpty { Text(t("empty")).foregroundStyle(.workbenchDetail).frame(maxWidth: .infinity, minHeight: 80 * scale) }
                else if grid {
                    let columns: [GridItem] = compactNode ? Array(
                        repeating: GridItem(.flexible(minimum: 0), spacing: 8 * scale),
                        count: rows.count == 1 ? 1 : 2
                    ) : [.init(.adaptive(minimum: 228 * scale), spacing: 8 * scale)]
                    LazyVGrid(columns: columns, spacing: 8 * scale) {
                        ForEach(rows) { row($0, tile: compactNode, single: rows.count == 1) }
                    }
                } else { LazyVStack(spacing: 8 * scale) { ForEach(rows) { row($0) } } }
            }.frame(maxHeight: .infinity)
                .allowsHitTesting(!compactNode || !rows.isEmpty)
            if chosen.count == 2 {
                let refs = chosen.compactMap { $0.failure == nil ? $0.value?.asset : nil }
                if refs.count == 2, refs.allSatisfy({ $0.kind == .image }) {
                    WorkflowImagePairButton { i in
                        let item = refs[i]
                        return try await controller.services.store.readOnlyAsset(id: item.assetID, reference: item)
                    }
                    .id(refs).workflowNodeControl(node.id)
                }
            }
            if compactNode && review {
                HStack(spacing: WorkbenchDesign.Space.iconLabelGap * scale) {
                    Text(t("selected") + " \(chosen.count) / \(rows.count)")
                        .font(cardCaption()).foregroundStyle(palette.secondaryColor)
                        .monospacedDigit().workflowLocalDrag { provider(chosen) } preview: { dragPreview(chosen) }.workflowNodeControl(node.id)
                    Spacer(minLength: 0)
                    Button { submit() } label: {
                        Text(primaryTitle).font(cardCaption(.semibold))
                            .padding(.horizontal, WorkbenchDesign.Space.labelInset * scale).frame(height: WorkbenchDesign.Height.control * scale)
                            .foregroundStyle(palette.canvasColor)
                            .background(palette.accentColor, in: WorkbenchControlShape.capsule)
                    }
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule)).disabled(continueDisabled).help(continueHelp).workflowNodeControl(node.id)
                }.padding(.leading, WorkbenchDesign.Space.iconLabelGap * scale).frame(height: WorkbenchDesign.Control.rowControl * scale)
            } else if !projectAsset {
                if !fitsPanel { selectionControls }
                HStack(spacing: WorkbenchDesign.Space.block * scale) {
                    let saveTitle = CommonText.saveSelectedToProjectAssetLibrary.text(language)
                    let saved = selectionSaved
                    Button(saveTitle) {
                        guard !selectionSaved else { return }
                        collect(chosen)
                    }
                    .workflowNodeControl(node.id)
                    .buttonStyle(WorkbenchGlassButtonStyle())
                    .help(t("library.add.help"))
                    .disabledWorkbenchAction(chosen.isEmpty || presentation.collecting || saved,
                        label: saved ? workflowText(language, "workflow.management.saved") : saveTitle,
                        help: t("library.add.help"))
                    Spacer(minLength: 0)
                    if review {
                        Button(primaryTitle) { submit() }.buttonStyle(WorkbenchPrimaryButtonStyle())
                            .disabled(continueDisabled)
                            .help(continueHelp)
                    }
                }
            }
            if !projectAsset {
                ZStack {
                    if let location = savedLocation, error == nil, !presentation.collecting {
                        HStack {
                            let message = CommonText.savedToProjectAssetLibrary.text(language)
                            let show = CommonText.showInProjectAssetLibrary.text(language)
                            Text(message).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).help(message)
                            Button(show) {
                                guard savedLocation == location else { error = .init("Container target changed.", code: "container.stale"); return }
                                navigation?.reveal(location)
                            }.workflowNodeControl(node.id).help(show)
                        }
                    }
                }.lineLimit(fitsPanel ? nil : 1).frame(height: fitsPanel ? nil : 20 * scale)
            }
        }.font(fitsPanel ? .body : .system(size: 11 * scale))
            .padding((compactNode ? WorkbenchDesign.Space.inset : WorkbenchDesign.Space.contentInset) * scale)
            .frame(height: fitsPanel ? nil : max(190, height) * scale)
            .contentShape(Rectangle())
            .background {
                ContainerRefresh(identity: ContainerRefreshIdentity(presentation: ObjectIdentifier(presentation), owner: controller.assetLibraryOwner,
                    graph: controller.selectedGraphID, path: controller.bodyPath, node: node, forcedStep: forcedStepID,
                    revisions: controller.containerDisplayRevision(for: node), language: language?.effectiveLanguageIdentifier,
                    languageRevision: language?.presentationContentRevision, readable: controller.canReadLibraryMetadata),
                    refresh: refresh)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .onChange(of: contentVisible) { _, visible in if !visible { presentation.playback.stop() } }
            .onDisappear { presentation.playback.stop() }
            .workbenchSheet(isPresented: settingsPresented, title: t("collectionSettings"), size: .read) {
                if let draft = presentation.ruleDraft {
                    WorkflowCollectionRuleEditor(draft: draft, review: review, library: library)
                }
            }
            .workbenchSheet(isPresented: rejectionPresented, title: t("rejectAll"), size: .ask) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(t("rejectHelp"))
                    HStack {
                        Button(role: .cancel) { rejectAll = false } label: {
                            Text(workspaceText(language, "cancel")).frame(maxWidth: .infinity)
                        }.keyboardShortcut(.cancelAction)
                        Button(role: .destructive) { rejectAll = false; submit(endAll: true) } label: {
                            Text(t("rejectAll")).frame(maxWidth: .infinity)
                        }
                    }.buttonStyle(WorkbenchGlassButtonStyle())
                }.padding(WorkbenchDesign.Space.contentInset)
            }
    }
    @ViewBuilder private var batchControls: some View {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset * scale) {
                    Stepper(t("perInput", ["count": String(repetitions)]), value: $presentation.repetitions, in: 1...64)
                        .help(t("perInput.help"))
                    let inputs = Set(chosen.compactMap { $0.record?.address.runID }).count
                    Text(t("runCount", ["inputs": String(inputs), "repetitions": String(repetitions), "total": String(inputs * repetitions)])).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }.disabled(!canDecide)
                WorkbenchPicker(workspaceText(language, "seedStrategy"), selection: $presentation.seedStrategy) {
                    WorkbenchChoice(workspaceText(language, "seedFixed"), value: WorkflowBatchSeedStrategy.fixed)
                    WorkbenchChoice(workspaceText(language, "seedAutomatic"), value: WorkflowBatchSeedStrategy.automatic)
                }.disabled(!canDecide)
    }

    private var continueDisabled: Bool {
        controller.isRunning || (!controller.hasPendingSaves && WorkflowContainerPresentation.continuationEnded(submission, stages: controller.batchStages))
            || (submission == nil && (!canDecide || chosen.isEmpty))
    }

    private var continueHelp: String {
        controller.hasPendingSaves && submission != nil ? workspaceText(language, "saveOnly.help")
            : submission != nil ? t("continueSaved.help") : primaryTitle
    }

    private var otherWaitingCall: WorkflowCallReference? {
        guard let snapshot else { return nil }
        let own = Set(snapshot.calls.map(\.id))
        let selectedParents = Set(chosen.compactMap { $0.record?.address.runID })
        for run in snapshot.runs where selectedParents.contains(run.id) {
            for record in run.planCheckpoint?.records ?? [] {
                if record.step.status == .waiting && record.step.decision == nil && !own.contains(record.id) {
                    return WorkflowCallReference(address: record.address, stepID: record.id)
                }
            }
        }
        return nil
    }
    private var canDecide: Bool { mutable && snapshot?.collectionComplete == true && !controller.isRunning && !controller.hasPendingSaves }
    private var primaryTitle: String {
        if controller.hasPendingSaves && submission != nil { return workspaceText(language, "saveOnly") }
        if submission != nil { return t("continueSaved") }
        return t(otherWaitingCall == nil ? "useContinue" : "confirm", ["count": String(chosen.count)])
    }
    private func square(_ item: ContainerItem, crop: Bool) -> some View {
        let shape = WorkbenchControlShape.rounded(WorkbenchDesign.Radius.block * scale)
        let unavailable = item.value == nil || item.failure != nil || !mutable
            || item.record.map { !controller.canEditContainerCall(.init(address: $0.address, stepID: $0.id)) } == true
        let content = Group {
            if let reference = item.value?.asset {
                let entry = SharedLibraryBrowserEntry(item: .init(key: reference.assetID.uuidString, title: name(item), detail: "", kind: .asset, role: "container", contentKind: reference.kind, readiness: .available), selection: .unavailable(""))
                WorkflowLibraryPreview(entry: entry, cache: cache, pixels: Int(300 * scale), load: {
                    try await controller.services.store.readOnlyAsset(id: reference.assetID, reference: reference)
                }, exactVersion: reference.sha256,
                   imageMode: crop && reference.kind == .image ? .fill : .fit)
            } else if let failure = item.failure {
                WorkbenchIssueText(raw: failure, key: item.failureCode, arguments: item.failureArguments ?? [:])
                    .font(cardCaption()).foregroundStyle(.red).padding(WorkbenchDesign.Space.iconLabelGap * scale)
            } else {
                Text(name(item)).font(cardCaption()).lineLimit(3).padding(WorkbenchDesign.Space.iconLabelGap * scale)
            }
        }
        return Group {
            if rows.count == 1, item.value?.asset?.kind == .image {
                content.frame(maxWidth: .infinity)
                    .background(shape.fill(palette.ink(WorkbenchDesign.Ink.block)))
            } else {
                shape.fill(palette.ink(WorkbenchDesign.Ink.block))
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { content }
            }
        }
            .clipShape(shape)
            .overlay { if selected(item) { shape.strokeBorder(palette.accentColor, lineWidth: WorkbenchDesign.Stroke.selection * scale) } }
            .modifier(WorkbenchGestureFeedback(shape: shape, ink: palette.foregroundColor))
            .onTapGesture(count: 2) { open(item) }
            .onTapGesture { currentItem = item.id; if !unavailable { toggle(item) } }
            .workflowLocalDrag { provider([item]) } preview: { dragPreview([item]) }
            .focusable().focusEffectDisabled()
            .onKeyPress(.space) {
                guard item.value != nil else { return .ignored }
                open(item)
                return .handled
            }
            .onKeyPress(.return) {
                guard !unavailable else { return .ignored }
                currentItem = item.id
                toggle(item)
                return .handled
            }
            .help(name(item))
            .accessibilityRepresentation {
                VStack {
                    Toggle(name(item), isOn: Binding(get: { selected(item) }, set: { value in
                        if !unavailable, value != selected(item) { toggle(item) }
                    })).disabled(unavailable).accessibilityIdentifier("container-select-" + item.id)
                    Button(t("viewFullContent")) { open(item) }
                        .disabled(item.value == nil)
                        .accessibilityIdentifier("container-preview-" + item.id)
                }
            }
    }

    @ViewBuilder private func selectionBox(_ item: ContainerItem) -> some View {
        if !projectAsset {
            Toggle(isOn: Binding(
                get: { selected(item) },
                set: { value in if value != selected(item) { toggle(item) } }
            )) { EmptyView() }.labelsHidden().toggleStyle(WorkbenchCheckboxStyle())
                .frame(minWidth: WorkbenchDesign.Height.control * scale, minHeight: WorkbenchDesign.Height.control * scale)
                .workflowNodeControl(node.id)
                .accessibilityLabel(name(item))
                .accessibilityIdentifier("container-select-" + item.id)
                .disabled(item.value == nil || item.failure != nil || (review && (!mutable || item.record.map { !controller.canEditContainerCall(.init(address: $0.address, stepID: $0.id)) } == true)))
        }
    }

    private func row(_ item: ContainerItem, tile: Bool = false, single: Bool = false) -> some View {
        let shape = WorkbenchControlShape.rounded(6 * scale)
        let bodyLayout = tile ? AnyLayout(VStackLayout(spacing: 5 * scale))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 6 * scale))
        let tools = tile ? AnyLayout(HStackLayout(spacing: 4 * scale)) : AnyLayout(VStackLayout(spacing: 4 * scale))
        return bodyLayout {
            if !tile { selectionBox(item) }
            VStack(alignment: .leading, spacing: 5 * scale) {
                if compactNode && !tile {
                    Text(name(item)).fontWeight(currentItem == item.id || selected(item) ? .semibold : .medium).lineLimit(2).help(name(item))
                } else if !compactNode {
                    Text(name(item)).fontWeight(currentItem == item.id || selected(item) ? .semibold : .medium).lineLimit(2).help(name(item)).textSelection(.enabled)
                }
                if let value = item.value {
                    if let reference = value.asset {
                        if ![WorkflowDataKind.image, .video, .audio, .text, .document, .vector].contains(reference.kind) {
                            WorkflowContainerStructuredAssetInfo(reference: reference, controller: controller)
                        } else {
                        let entry = SharedLibraryBrowserEntry(item: .init(key: reference.assetID.uuidString, title: name(item), detail: "", kind: .asset, role: "container", contentKind: reference.kind, readiness: .available), selection: .unavailable(""))
                        let preview = WorkflowLibraryPreview(entry: entry, cache: cache, pixels: Int(300 * scale), load: {
                            try await controller.services.store.readOnlyAsset(id: reference.assetID, reference: reference)
                        }, exactVersion: reference.sha256,
                           imageMode: tile && !single && reference.kind == .image ? .fill : .fit,
                           waveformTint: palette.accentColor,
                           waveformHeight: reference.kind == .audio ? 44 * scale : nil)
                        // On the canvas the thumbnail moves the card. The hand
                        // remains the asset drag source in both presentations.
                        if tile {
                            if reference.kind == .audio {
                                preview.frame(maxWidth: .infinity)
                            } else if single && reference.kind == .image {
                                preview.frame(maxWidth: .infinity, minHeight: 38 * scale)
                            } else if reference.kind == .image {
                                Color.clear.aspectRatio(1, contentMode: .fit)
                                    .overlay { preview }.clipped()
                            } else {
                                preview.frame(maxWidth: .infinity, maxHeight: .infinity).aspectRatio(1, contentMode: .fit)
                            }
                            Text(name(item)).fontWeight(currentItem == item.id || selected(item) ? .semibold : .medium)
                                .lineLimit(1).truncationMode(.tail).help(name(item))
                        } else {
                            let size: CGFloat = reference.kind == .audio ? 68 : (grid ? 105 : 38)
                            let thumbnail = preview.frame(minWidth: grid ? 140 * scale : nil,
                                maxWidth: .infinity, minHeight: size * scale, maxHeight: size * scale)
                            if compactNode { thumbnail }
                            else { thumbnail.workflowLocalDrag { provider([item]) } preview: { dragPreview([item]) } }
                        }
                        if reference.kind == .audio { audioControls(reference).workflowNodeControl(node.id) }
                        else if reference.kind == .video {
                            Button { open(item) } label: { Label(workspaceText(language, "play"), systemImage: "play.fill") }
                                .workflowNodeControl(node.id)
                                .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                        }
                        }
                    } else if case .data(.text(let text)) = value {
                        Text(String(text.prefix(300))).lineLimit(3).foregroundStyle(.workbenchDetail).textSelection(.enabled)
                    } else {
                        Text(item.concept.map { WorkflowValueCompatibility.conceptTitle($0, language: language) }
                             ?? WorkflowCanvasPresentation.kind(value.kind, language: language)).foregroundStyle(.workbenchDetail)
                        Text(workflowText(language, "workflow.compatibility.producer") + " · " +
                             (item.producer?.title ?? workflowText(language, "metadata.panel.unknown"))).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        ForEach(item.consumers) { match in
                            Text(match.displayTitle(language) + " · " + match.displayPort(language) + " · " +
                                 workflowText(language, "workflow.compatibility.status." + match.result.status.rawValue)).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(2)
                        }
                        if item.consumers.isEmpty { Text(workflowText(language, "workflow.compatibility.noReceivers")).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                    }
                }
                if let failure = item.failure { WorkbenchIssueText(raw: failure, key: item.failureCode, arguments: item.failureArguments ?? [:]).foregroundStyle(.red) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            tools {
                if tile { selectionBox(item) }
                Image(systemName: "hand.draw").font(.system(size: 16 * scale)).frame(width: 28 * scale, height: 28 * scale)
                    .contentShape(Rectangle()).workflowLocalDrag { provider([item]) } preview: { dragPreview([item]) }
                    .help(t("dragAsset")).accessibilityLabel(t("dragAsset"))
            Button { open(item) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 16 * scale)).frame(width: 28 * scale, height: 28 * scale) }
                .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).accessibilityLabel(t("viewFullContent")).help(t("viewFullContent.help")).disabled(item.value == nil)
            }.workflowNodeControl(node.id)
        }.padding(4 * scale)
            .background(currentItem == item.id || selected(item) ? palette.ink(WorkbenchDesign.Ink.listSelected) : .clear, in: shape)
            .modifier(WorkbenchGestureFeedback(shape: shape, ink: palette.foregroundColor))
            .onTapGesture(count: 2) { open(item) }.onTapGesture { currentItem = item.id }
            .focusable().focusEffectDisabled().onKeyPress(.space) { open(item); return .handled }
            .accessibilityIdentifier("container-item-" + item.id)
    }
    @ViewBuilder private func audioControls(_ reference: WorkflowAssetReference) -> some View {
        let playback = presentation.playback
        let isPlaying = playback.reference == reference && playback.transport.state == .playing
        HStack(spacing: 4 * scale) {
            Button {
                Task { do { try await playback.toggle(reference, controller: controller) } catch { self.error = .init(presenting: error, fallbackCode: "container.issue.actionFailed") } }
            } label: { Image(systemName: isPlaying ? "pause.fill" : "play.fill").frame(width: 28 * scale, height: 28 * scale) }
                .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).accessibilityLabel(workspaceText(language, isPlaying ? "pause" : "play"))
            if playback.reference == reference, let format = playback.format {
                Slider(value: Binding(get: { Double(playback.transport.positionFrame) }, set: { value in
                    do { try playback.transport.seek(toFrame: Int64(value)) } catch { self.error = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
                }), in: 0...Double(max(1, format.frameCount - 1))).accessibilityLabel(workspaceText(language, "seek"))
            }
        }
    }
    private func sourceCall(_ item: ContainerItem) -> WorkflowCallReference? {
        if case .runtime(let source) = item.source { return source.call }
        if let record = item.record { return .init(address: record.address, stepID: record.id) }
        return nil
    }
    private func showInLibrary(_ items: [ContainerItem]) {
        let sources = items.compactMap(\.source)
        guard !sources.isEmpty else { return }
        navigation?.reveal(.init(controller: controller, source: .sources(sources), name: displayTitle))
    }
    private func batchTitle(_ scope: WorkflowContainerScope?) -> String {
        guard let scope else { return "" }
        let index = (scopes.firstIndex(of: scope) ?? 0) + 1
        let date = controller.batchStages.first { $0.id == scope.stageID }?.createdAt
            ?? controller.runs.first { $0.id == scope.runID }?.createdAt
        return t("batch", ["index": String(index)]) + (date.map { " · " + WorkflowHumanPresentation.date($0, language: language) } ?? "")
    }
    private var arrivalSummary: String {
        let arrived = t(rows.count == 1 ? "arrivedOne" : "arrived", ["count": String(rows.count)])
        guard let snapshot else { return arrived }
        let failures = snapshot.stage?.attempts.filter { [.failed, .cancelled].contains($0.state) }.count ?? snapshot.runs.filter { [.failed, .cancelled].contains($0.status) }.count
        return arrived + (failures == 0 ? "" : " · " + t("failed") + " \(failures)")
    }
    private func transferSources(_ items: [ContainerItem]) -> [WorkflowLibrarySource] {
        var seen = Set<String>()
        return items.compactMap(\.source).filter { seen.insert($0.key).inserted }
    }
    private func dragPreview(_ items: [ContainerItem]) -> some View {
        Label(items.count == 1 ? name(items[0]) : t("selected") + " \(transferSources(items).count)", systemImage: "doc.on.doc")
            .font(.callout).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
    private func provider(_ items: [ContainerItem]) -> NSItemProvider {
        guard let owner = controller.assetLibraryOwner else { return NSItemProvider() }
        let sources = transferSources(items)
        return WorkflowCanvasTransfer.library(owner: owner, sources: sources).itemProvider()
    }
    private func name(_ item: ContainerItem) -> String {
        item.displayName(assets: controller.availableAssets, metadata: library?.metadata, fallback: CommonText.asset.text(language) + " \(item.ordinal)")
    }
    private func refresh() {
        guard controller.canReadLibraryMetadata else {
            snapshot = nil; rows = []; staticSourceRows = []; presentation.projectedIdentity = nil; return
        }
        let history = forcedStepID == nil ? controller.history(for: node.id) : controller.runs.filter { $0.planCheckpoint?.records.contains(where: { $0.id == forcedStepID }) == true }
        let records = history.flatMap { run in (run.planCheckpoint?.records ?? []).filter { $0.step.node.id == node.id && $0.step.node.operationID == node.operationID } }
        var seen = Set<String>()
        scopes = records.compactMap { record in
            let stage = controller.batchStages.first { $0.attempts.contains { $0.runID == record.address.runID } }
            let scope = WorkflowContainerScope(stageID: stage?.id, runID: stage == nil ? record.address.runID : nil, path: record.address.path)
            return seen.insert(scope.key).inserted ? scope : nil
        }
        if selectedScope == nil {
            if let forcedStepID, let record = records.first(where: { $0.id == forcedStepID }) {
                selectedScope = scopes.first { scope in scope.path == record.address.path && (scope.runID == record.address.runID || controller.batchStages.first(where: { $0.id == scope.stageID })?.attempts.contains(where: { $0.runID == record.address.runID }) == true) }
            } else { selectedScope = scopes.last }
        }
        if let selectedScope, scopes.contains(where: { $0 == selectedScope }) { snapshot = try? controller.containerSnapshot(selectedScope) }
        else if selectedScope != nil { snapshot = nil; error = .init("Container target changed.", code: "container.stale") }
        else { snapshot = nil }
        let plans = controller.runs.compactMap { $0.planCheckpoint?.plan }
        let dependencies = ContainerProjectionIdentity.dependencies(snapshot: snapshot, sources: node.librarySources ?? [], runs: controller.runs)
        let identity = ContainerProjectionIdentity(owner: controller.assetLibraryOwner, node: node, scope: selectedScope,
            runs: dependencies.map(ContainerProjectionIdentity.withoutDrafts), plans: plans, tools: controller.tools,
            language: language?.effectiveLanguageIdentifier, languageRevision: language?.presentationContentRevision)
        if presentation.projectedIdentity == identity {
            let records = Dictionary(uniqueKeysWithValues: (snapshot?.calls ?? []).map { ($0.id, $0) })
            rows = rows.map { row in var value = row; if let record = row.record { value.record = records[record.id] }; return value }
            return
        }
        #if DEBUG
        let started = CFAbsoluteTimeGetCurrent()
        defer { WorkflowCanvasUpdateProbe.containerProjection?(node.id, CFAbsoluteTimeGetCurrent() - started) }
        #endif
        presentation.projectedIdentity = identity
        if let sources = node.librarySources {
            staticSourceRows = sources.enumerated().map { index, source in
                do {
                    let value = try WorkflowAssetContainer.sourceValues([source], runs: controller.runs)[0]
                    return .init(id: source.key, itemID: source.key, value: value, record: nil, source: source, failure: nil, ordinal: index + 1)
                } catch { return .init(id: source.key, itemID: source.key, value: nil, record: nil, source: nil, failure: error.localizedDescription, ordinal: index + 1, failureCode: DIssue.presentation(for: error)?.code ?? "container.issue.sourceUnavailable", failureArguments: DIssue.presentation(for: error)?.arguments) }
            }
        }
        rows = projectedRows().map { source in
            var item = source
            item.captureAnnotationKey(owner: controller.assetLibraryOwner)
            if let value = item.value, value.asset == nil, value.kind != .text {
                item.concept = value.datum.flatMap(WorkflowInputContract.concept)
                item.producer = item.exactProducer(in: controller.runs)
                let matches = WorkflowValueCompatibility.concreteConsumers(value, plans: plans, tools: controller.tools, language: language)
                    + WorkflowValueCompatibility.consumers(value, language: language)
                var seen = Set<String>()
                item.consumers = Array(matches.filter {
                    [.direct, .conversion].contains($0.result.status) && seen.insert($0.id).inserted
                }.prefix(2))
            }
            return item
        }
        previewSelection.formIntersection(Set(rows.map(\.id)))
    }
    private func toggle(_ item: ContainerItem) {
        guard item.failure == nil, item.value != nil else { return }
        if review, let record = item.record, let input = record.step.inputs["input"] {
            var ids = record.step.containerSelectionDraft ?? []
            if let i = ids.firstIndex(of: item.itemID) { ids.remove(at: i) } else { ids.append(item.itemID) }
            do { try controller.editContainerSelection(call: .init(address: record.address, stepID: record.id), input: input, selectedIDs: ids); refresh() }
            catch { self.error = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
        } else { if !previewSelection.insert(item.id).inserted { previewSelection.remove(item.id) } }
    }
    private func selectAll(clear: Bool = false, invert: Bool = false) {
        if review, let snapshot {
            do {
                for record in snapshot.calls where record.step.decision == nil && record.step.status == .waiting {
                    guard let input = record.step.inputs["input"] else { continue }
                    let available = try WorkflowAssetContainer.items(in: input).filter(\.selectable).map(\.id)
                    let ids = clear ? [] : invert ? available.filter { !(record.step.containerSelectionDraft ?? []).contains($0) } : available
                    try controller.editContainerSelection(call: .init(address: record.address, stepID: record.id), input: input, selectedIDs: ids)
                }
                refresh()
            } catch { self.error = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
        } else { previewSelection = clear ? [] : Set(rows.filter { $0.value != nil && $0.failure == nil && (!invert || !previewSelection.contains($0.id)) }.map(\.id)) }
    }
    private func submit(endAll: Bool = false) {
        guard let snapshot else { return }
        let saved = submission, count = repetitions, strategy = seedStrategy
        let choices = snapshot.calls.filter { $0.step.status == .waiting && $0.step.decision == nil }.map {
            WorkflowContainerChoice(call: .init(address: $0.address, stepID: $0.id), selectedIDs: endAll ? [] : $0.step.containerSelectionDraft ?? [])
        }
        Task {
            do {
                let intent: WorkflowContainerSubmission
                if let saved, controller.hasPendingSaves {
                    _ = try await controller.retryContainerSaving(saved.scope); refresh(); return
                }
                if let saved { intent = saved }
                else {
                    let fresh = try WorkflowContainerPresentation.submissionSnapshot(displayed: snapshot, fresh: controller.containerSnapshot(snapshot.scope))
                    intent = try await controller.submitContainer(fresh, choices: choices, repetitions: count, seedStrategy: strategy, endAll: endAll)
                }
                if let next = try await controller.continueContainerSubmission(intent) { await controller.runBatchStage(next) }
                else if !endAll && otherWaitingCall == nil { error = .init("Other human gates remain.", code: "container.otherGates.saved") }
                refresh()
            } catch { self.error = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
        }
    }
    private func retryCollection() async {
        await controller.processCollectionRequests(retryFailed: true) { request in
            guard request.folderID != nil || request.tagIDs?.isEmpty == false else { return }
            guard let library, controller.assetLibraryOwner == request.owner else { throw SharedLibraryError.staleAnnotation }
            try library.applyCollectionOrganization(request, runs: controller.runs)
        }
    }
    private func collect(_ items: [ContainerItem]) {
        guard let owner = controller.assetLibraryOwner else { return }
        var seen = Set<String>()
        let sources = items.compactMap(\.source).filter { seen.insert($0.key).inserted }
        let location = WorkflowLibraryContext(controller: controller, source: .sources(sources), name: displayTitle)
        guard !projectAsset, !presentation.collecting, !sources.isEmpty else { return }
        presentation.collecting = true
        error = nil
        Task {
            defer { presentation.collecting = false }
            do {
                try await controller.setCollected(sources, collected: true, owner: owner)
                guard location.isCurrent(in: controller) else { return }
                presentation.savedSelection = items.map(\.id)
                presentation.collectionLocation = location
            } catch { self.error = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
        }
    }
    private func open(_ item: ContainerItem) {
        guard let model, let value = item.value, model.projectSession.workflow === controller else { return }
        do {
            if case .runtime(let source) = item.source { guard try source.resolve(in: controller.runs) == value else { throw DIssue("Container source changed.", code: "container.stale") } }
            try model.viewers.open(.init(title: name(item), subtitle: snapshot?.runs.first.map { WorkflowHumanPresentation.date($0.createdAt, language: language, seconds: true) } ?? "", value: value, call: { if case .runtime(let source) = item.source { return source.call }; return item.record.map { .init(address: $0.address, stepID: $0.id) } }(), runtimeSource: { if case .runtime(let source) = item.source { return source }; return nil }()), model: model, language: language)
        } catch { self.error = .init(presenting: error, fallbackCode: "container.issue.actionFailed") }
    }
}

/// One visible row's summary. Read through the existing exact Store reader once;
/// release full decoded bytes after validation and retain only bounded display facts.
private struct WorkflowContainerStructuredAssetInfo: View {
    private struct Identity: Hashable {
        let reference: WorkflowAssetReference
        let instanceID: UUID?
        let visible: Bool
    }
    let reference: WorkflowAssetReference
    let controller: WorkflowController
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workbenchContentVisible) private var visible
    @State private var concept: String?
    @State private var pitch: WorkflowPitchSummary?
    @State private var producerID: String?
    @State private var receivers: [WorkflowConsumerMatch] = []
    @State private var failure: DIssue?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let pitch { PitchResultReadout(summary: pitch) }
            Text(concept.map { WorkflowValueCompatibility.conceptTitle($0, language: language) }
                 ?? WorkflowCanvasPresentation.kind(reference.kind, language: language))
            Text(workflowText(language, "workflow.compatibility.producer") + " · " +
                 (producerID.flatMap { WorkflowRegistry.standard.operation($0) }.map { WorkflowCanvasPresentation.operationTitle($0.definition, language: language) }
                  ?? workflowText(language, "metadata.panel.unknown")))
            ForEach(receivers) { match in
                Text(match.displayTitle(language) + " · " + match.displayPort(language) + " · " + workflowText(language, "workflow.compatibility.status." + match.result.status.rawValue)).lineLimit(2)
            }
            if receivers.isEmpty { Text(workflowText(language, "workflow.compatibility.noReceivers")) }
            if let failure { WorkbenchIssueText(raw: failure.reason, key: failure.code, arguments: failure.arguments ?? [:]).foregroundStyle(.red) }
        }.workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
        .task(id: Identity(reference: reference, instanceID: controller.projectInstanceID, visible: visible)) {
            pitch = nil; concept = nil; producerID = nil; receivers = []; failure = nil
            guard visible else { return }
            let owner = controller.assetLibraryOwner
            do {
                let content = try await controller.services.store.readOnlyAsset(id: reference.assetID, reference: reference)
                try Task.checkCancellation()
                guard controller.assetLibraryOwner == owner else { return }
                if reference.kind == .pitch {
                    let summary = try await Task.detached(priority: .utility) { try WorkflowPitchSummary(content.data) }.value
                    try Task.checkCancellation()
                    guard controller.assetLibraryOwner == owner else { return }
                    pitch = summary
                }
                producerID = content.metadata.record?.operationID
                let decoded = try? JSONDecoder().decode(WorkflowDatum.self, from: content.data)
                if let decoded { try decoded.validate(); concept = WorkflowInputContract.concept(of: decoded) }
                let matches = WorkflowValueCompatibility.concreteConsumers(.asset(reference), decodedAsset: decoded,
                    plans: controller.runs.compactMap { $0.planCheckpoint?.plan }, tools: controller.tools, language: nil)
                    + WorkflowValueCompatibility.consumers(.asset(reference), decodedAsset: decoded, language: nil)
                var seen = Set<String>()
                receivers = Array(matches.filter { [.direct, .conversion].contains($0.result.status) && seen.insert($0.id).inserted }.prefix(2))
            } catch is CancellationError { }
            catch { failure = .init(presenting: error, fallbackCode: "container.issue.sourceUnavailable") }
        }
        .onDisappear { pitch = nil; concept = nil; producerID = nil; receivers = []; failure = nil }
    }
}

private struct WorkflowContainerLibraryKey: EnvironmentKey {
    static let defaultValue: SharedLibraryStore? = nil
}
extension EnvironmentValues {
    var workflowContainerLibrary: SharedLibraryStore? {
        get { self[WorkflowContainerLibraryKey.self] }
        set { self[WorkflowContainerLibraryKey.self] = newValue }
    }
}

/// One explicit player per container, shared with its enlarged presentation.
/// Closing, collapsing or hiding the container releases the existing transport.
@MainActor @Observable final class WorkflowContainerPlayback {
    let transport = AudioTransport(recordingEnabled: false)
    private(set) var reference: WorkflowAssetReference?
    private(set) var format: DDocuments.AudioFormatInfo?
    private var generation = UUID()
    func toggle(_ ref: WorkflowAssetReference, controller: WorkflowController) async throws {
        if reference == ref {
            if transport.state == .playing { transport.pause() } else { try transport.play() }
            return
        }
        stop(); let request = generation, owner = controller.assetLibraryOwner
        let (url, asset) = try await controller.services.store.workflowMedia(ref)
        let policy = try await controller.services.store.workflowAudioPlaybackPolicy(ref)
        guard request == generation, controller.assetLibraryOwner == owner, let format = asset.metadata.audio?.format else { return }
        try transport.preparePlayback(url: url, format: format, policy: policy)
        self.reference = ref; self.format = format; try transport.play()
    }
    func stop() { generation = UUID(); transport.shutdown(); reference = nil; format = nil }
}
