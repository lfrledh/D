import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

/// One preview owns one reader, full reference and request generation. Both
/// success and failure use this path, including readers which ignore cancellation.
@MainActor @Observable final class WorkflowAssetPreviewState {
    struct Identity: Hashable {
        let controller: ObjectIdentifier
        let store: ObjectIdentifier
        let reference: WorkflowAssetReference

        @MainActor init(controller: WorkflowController, reference: WorkflowAssetReference) {
            self.controller = ObjectIdentifier(controller)
            store = ObjectIdentifier(controller.services.store)
            self.reference = reference
        }
    }

    private(set) var identity: Identity?
    private(set) var data: Data?
    private(set) var sourceMetadata: String?
    private(set) var failure: DIssue?
    private var request: UUID?

    func invalidate() {
        request = nil; identity = nil
        data = nil; sourceMetadata = nil; failure = nil
    }

    func load(identity: Identity, preview: () async throws -> Data?, metadata: () async throws -> String) async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        self.request = request; self.identity = identity
        data = nil; sourceMetadata = nil; failure = nil
        func isCurrent() -> Bool {
            !Task.isCancelled && self.request == request && self.identity == identity
        }
        do {
            let bytes = try await preview()
            guard isCurrent() else { return }
            let source = try await metadata()
            guard isCurrent() else { return }
            data = bytes; sourceMetadata = source
        } catch {
            guard isCurrent() else { return }
            data = nil; sourceMetadata = nil; failure = .init(presenting: error, fallbackCode: "workflow.stepStatus.failed")
        }
    }
}

/// The actual history recovery action distinguishes saving a terminal failure
/// from an explicit calculation retry. Neither decision is inferred from text.
struct WorkflowRunRecoveryButton: View {
    let controller: WorkflowController
    let run: WorkflowRun
    let readOnly: Bool
    @Environment(\.dLanguageStore) private var languageStore

    var body: some View {
        let savingFailure = run.status == .saving && run.planCheckpoint?.records.contains {
            $0.address.path.count == 1 && $0.step.status == .failed
        } == true
        let exportStep = controller.retryableExportStep(in: run)
        let key = exportStep != nil ? "workflow.action.retryMissingExport" : savingFailure ? "workflow.action.saveFailureRecord" : run.status == .failed ? "workflow.action.retryComputation" : run.status == .saving ? "workflow.dock.retrySave" : "workflow.action.resume"
        let title = key == "workflow.action.resume" && WorkflowReviewStatus.allReviewed(run)
            ? consistencyText(languageStore, "DECISION-CONTINUE") : workflowText(languageStore, key)
        Button(title) {
            Task {
                if run.status == .saving { await controller.retryRunSaving(runID: run.id) }
                else { await controller.resume(runID: run.id, confirmingExport: exportStep) }
            }
        }
        .disabled(readOnly)
        .accessibilityIdentifier("workflow-run-recovery-" + run.id.uuidString)
        .help(run.status == .saving ? workspaceText(languageStore, "saveOnly.help") : "")
        .workbenchHelp(savingFailure ? "RECOVERY-SAVE-FAILURE" : run.status == .failed ? "RECOVERY-RECOMPUTE" : run.status == .saving ? nil : "DECISION-CONTINUE", unavailableReason: readOnly ? canvasHelpReason(controller, readOnly: readOnly, language: languageStore) : nil, target: "run:\(run.id):\(run.graph.id):\(run.status)")
    }
}

struct WorkflowAssetPreview: View {
    let controller: WorkflowController
    let reference: WorkflowAssetReference
    var expandedMedia = false
    @State var state = WorkflowAssetPreviewState()
    @State private var inspectImage: NSImage?
    @Environment(\.dLanguageStore) private var languageStore
    @Environment(\.workflowViewerModel) private var viewerModel
    @Environment(\.workflowViewerOpenAsset) private var openViewerAsset

    private var identity: WorkflowAssetPreviewState.Identity { .init(controller: controller, reference: reference) }
    private var data: Data? { state.identity == identity ? state.data : nil }
    private var failure: String? { state.identity == identity ? state.failure.map { workbenchIssueSummary($0, language: languageStore) } : nil }
    private var sourceMetadata: String? { state.identity == identity ? state.sourceMetadata : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch reference.kind {
            case .text:
                if let data {
                    if let text = String(data: data, encoding: .utf8) {
                        WorkbenchScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(maxHeight: 150)
                    } else {
                        previewError(workflowText(
                            languageStore,
                            "workflow.preview.invalidText",
                            fallback: "文字预览不是有效的 UTF-8。"
                        ))
                    }
                } else if let failure { previewError(failure) } else { ProgressView() }
            case .image:
                if let data {
                    if let image = NSImage(data: data) {
                        Button {
                            if let openViewerAsset { openViewerAsset(reference) }
                            else if let viewerModel,viewerModel.projectSession.workflow === controller {
                                do { try viewerModel.viewers.open(.init(title:controller.availableAssets.first { $0.id == reference.assetID }?.name ?? WorkbenchBuildInfo.displayName,subtitle:viewerModel.manifest?.name ?? "",value:.asset(reference)),model:viewerModel,language:languageStore) }
                                catch { controller.reportIssue(error as? DIssue ?? DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                            } else { inspectImage=image }
                        } label: {
                            Image(nsImage: image).resizable().scaledToFit()
                                .frame(maxHeight: expandedMedia ? nil : 180)
                                .workbenchMediaAspectRatio(expandedMedia ? image.size.width / max(1, image.size.height) : nil)
                        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .rectangle))
                            .help(metadataText(languageStore, "inspectImage"))
                    } else {
                        previewError(workflowText(
                            languageStore,
                            "workflow.preview.invalidImage",
                            fallback: "图像预览无法解码。"
                        ))
                    }
                } else if let failure { previewError(failure) } else { ProgressView() }
            case .audio, .video:
                Button(workflowText(languageStore, "workflow.preview.playMedia", fallback: "打开播放预览"), systemImage: "play.circle") {
                    if let openViewerAsset { openViewerAsset(reference) }
                    else { controller.mediaPreviewReference = reference }
                }
            default:
                Text(workflowText(
                    languageStore,
                    "workflow.preview.unsupported",
                    fallback: "此引用不能作为单项预览。"
                )).foregroundStyle(.workbenchDetail)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let sourceMetadata {
                DisclosureGroup(workflowText(
                    languageStore,
                    "workflow.preview.provenance",
                    fallback: "来源与实际执行参数（本地记录）"
                )) {
                    WorkbenchScrollView { Text(sourceMetadata).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled) }
                        .frame(maxHeight: 180)
                }
            }
        }
        .workbenchSheet(isPresented: Binding(get: { inspectImage != nil }, set: { if !$0 { inspectImage = nil } }), title: workflowText(languageStore, "childPanel.name.preview"), size: .media) {
            if let inspectImage {
                Image(nsImage: inspectImage).resizable().scaledToFit()
                    .workbenchMediaAspectRatio(inspectImage.size.width / max(1, inspectImage.size.height))
            }
        }
        .task(id: identity) {
            await state.load(identity: identity, preview: {
                [.audio, .video].contains(reference.kind) ? nil : try await controller.preview(reference)
            }, metadata: { try await controller.metadata(reference) })
        }
        .onDisappear { if state.identity == identity { state.invalidate() } }
    }

    private func previewError(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
    }
}

struct WorkflowCandidatePreview: View {
    let controller: WorkflowController
    let candidate: WorkflowCandidate
    let selected: Bool
    let onSelect: (() -> Void)?
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dLanguageStore) private var languageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
                if let asset = candidate.asset {
                    WorkflowAssetPreview(controller: controller, reference: asset)
                }
                Button { onSelect?() } label: { HStack {
                    Text(workflowText(
                        languageStore,
                        "workflow.candidate.seed",
                        fallback: "seed {seed}",
                        arguments: ["seed": candidate.seed]
                    )).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced()
                    Spacer()
                    if selected {
                        Label(workflowText(languageStore, "workflow.candidate.highlighted"),
                              systemImage: "checkmark.circle.fill")
                    }
                }
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .rounded(8), hoverOpacity: WorkbenchDesign.Ink.hover)).disabled(onSelect == nil)
                if let error = candidate.error {
                    Label(workflowText(languageStore, candidate.errorCode ?? "workflow.stepStatus.failed", arguments: candidate.errorArguments ?? [:]), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .padding(7)
            .fontWeight(selected ? .semibold : nil)
            .background(selected ? displayPreferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.listSelected) : .clear,
                        in: WorkbenchControlShape.rounded(8))
    }
}

struct WorkflowWaitingDecision: View {
    let controller: WorkflowController
    let step: WorkflowStepRun
    let readOnly: Bool
    let preview: @MainActor (WorkflowAssetReference) async throws -> Data
    var flatControls = false
    var focusedReview = false
    @State private var draft = ""
    @State private var highlightedCandidateID: UUID?
    @State private var acceptPartial = false
    @State private var loadedReference: WorkflowAssetReference?
    @Environment(\.dLanguageStore) private var languageStore

    private var candidates: [WorkflowCandidate] {
        step.outputs.values.flatMap(\.candidates)
    }

    private var textReference: WorkflowAssetReference? {
        step.outputs.values.compactMap(\.asset).first { $0.kind == .text }
    }

    private var textReady: Bool { textReference != nil && loadedReference == textReference }
    private var decisionDisabled: Bool { readOnly || controller.isRunning }
    private var interaction: WorkflowInteraction {
        controller.registry.operation(step.node.operationID)?.definition.interaction ?? .none
    }

    var body: some View {
        if interaction == .containerReview {
            WorkflowAssetContainerView(controller: controller, node: step.node, forcedStepID: step.id,
                                       height: 340, focusedReview: focusedReview)
        } else { legacyBody }
    }
    private var legacyBody: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !focusedReview {
                Text(workflowText(languageStore, "workflow.decision.title")).font(.headline)
            }
            if interaction == .textReview {
                NativeTextEditor(value: draft, editEpoch: 0,
                    isEditable: !readOnly && textReady,
                    accessibilityIdentifier: "workflow-review-text", onEdit: { value in
                        guard !readOnly && textReady else { return }
                        draft = value
                        controller.editReviewText(stepID: step.id, text: value)
                    }, liveValue: Binding(get: {
                        // The controller accepts this exact waiting step synchronously.
                        // Read its accepted draft at native update time so a retained
                        // parent's older value snapshot cannot overwrite local typing.
                        controller.runs.lazy.flatMap { WorkflowWorkspacePanels.records(in: $0) }
                            .first { $0.step.id == step.id && $0.step.node.id == step.node.id }?.step.reviewTextDraft ?? draft
                    }, set: { _ in }))
                    .frame(minHeight: focusedReview ? nil : 100, maxHeight: focusedReview ? .infinity : nil)
                    .workbenchInputSurface()
                    .task(id: textReference?.version) { await loadDraft() }
                HStack {
                    Button(workflowText(languageStore, "workflow.action.acceptText")) {
                        decide(accept: true, text: draft, candidateID: nil)
                    }.workbenchHelp("DECISION-ACCEPT")
                        .modifier(WorkflowDecisionPrimaryStyle(flat: flatControls))
                        .disabled(!textReady)
                    Button(workflowText(languageStore, "workflow.action.reject"), role: .destructive) {
                        decide(accept: false, text: nil, candidateID: nil)
                    }.workbenchHelp("DECISION-REJECT")
                }
                .disabled(decisionDisabled)
            } else if interaction == .candidateReview {
                if focusedReview {
                    WorkbenchScrollView { candidateMaterials }
                } else {
                    candidateMaterials
                }
                HStack {
                    Button(workflowText(languageStore, "workflow.action.acceptHighlighted")) {
                        decide(accept: true, text: nil, candidateID: highlightedCandidateID)
                    }.workbenchHelp("DECISION-ACCEPT")
                    .modifier(WorkflowDecisionPrimaryStyle(flat: flatControls))
                    .disabled(readOnly || highlightedCandidateID == nil ||
                              (candidates.contains { $0.error != nil } && !acceptPartial))
                    Button(workflowText(languageStore, "workflow.action.reject"), role: .destructive) {
                        decide(accept: false, text: nil, candidateID: nil)
                    }.workbenchHelp("DECISION-REJECT")
                        .disabled(readOnly)
                }
            } else {
                Text(workflowText(
                    languageStore,
                    "workflow.decision.explicit",
                    fallback: "此步骤等待明确决定。"
                )).foregroundStyle(.workbenchDetail)
                Button(workflowText(languageStore, "workflow.action.reject"), role: .destructive) {
                    decide(accept: false, text: nil, candidateID: nil)
                }.workbenchHelp("DECISION-REJECT")
                    .disabled(readOnly)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private var candidateMaterials: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(candidates) { candidate in
                WorkflowCandidatePreview(
                    controller: controller,
                    candidate: candidate,
                    selected: highlightedCandidateID == candidate.id,
                    onSelect: { highlightedCandidateID = candidate.id }
                )
            }
            if candidates.contains(where: { $0.error != nil }) {
                Toggle(workflowText(
                    languageStore,
                    "workflow.decision.acceptPartial",
                    fallback: "接受部分成功的候选"
                ), isOn: $acceptPartial).toggleStyle(WorkbenchCheckboxStyle()).disabled(readOnly)
            }
        }
    }

    private func loadDraft() async {
        guard let reference = textReference, loadedReference != reference else { return }
        do {
            if let saved = step.reviewTextDraft {
                draft = saved
            } else {
                let data = try await preview(reference)
                try Task.checkCancellation()
                guard let text = String(data: data, encoding: .utf8) else {
                    throw DIssue(workflowText(
                        languageStore,
                        "workflow.decision.invalidText",
                        fallback: "确认文字不是有效 UTF-8。"
                    ), code: "workflow.decision.invalidText")
                }
                draft = text
            }
            loadedReference = reference
        } catch is CancellationError {
            // A removed waiting editor must not write its late load into another selection.
        } catch {
            controller.reportIssue(.init(presenting: error, fallbackCode: "workflow.stepStatus.failed"))
        }
    }

    private func decide(accept: Bool, text: String?, candidateID: UUID?) {
        guard !decisionDisabled, !accept || interaction != .textReview || textReady else { return }
        Task {
            await controller.decide(stepID: step.id, accept: accept, text: text,
                                    candidateID: candidateID, acceptPartial: acceptPartial)
        }
    }
}

private struct WorkflowRunPlanSheet: View {
    let preview: WorkflowRunPreview
    let readOnly: Bool
    let onCancel: () -> Void
    let onRun: () -> Void
    @Environment(\.dLanguageStore) private var languageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(preview.only
                 ? workflowText(languageStore, "workflow.plan.rerunTitle")
                 : workflowText(languageStore, "workflow.plan.runTitle"))
                .font(.title2.weight(.semibold))
            Text(workflowText(
                languageStore,
                "workflow.plan.description",
                fallback: "以下计划由运行协调器提供；界面原样显示，不推断或改写执行、复用与等待状态。"
            ))
                .foregroundStyle(.workbenchDetail)
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    let lines = WorkflowCanvasPresentation.planLines(preview.lines)
                    if lines.isEmpty {
                        Text(workflowText(languageStore, "workflow.plan.empty"))
                            .foregroundStyle(.workbenchDetail)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        HStack(alignment: .top) {
                            Text("\(index + 1).").font(.body.monospacedDigit()).foregroundStyle(.workbenchDetail)
                            Text(line).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(workflowText(languageStore, "workflow.action.cancel"), action: onCancel)
                Button(workflowText(languageStore, "workflow.plan.submit"), action: onRun)
                    .buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(readOnly)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .interactiveDismissDisabled(false)
        .accessibilityIdentifier("workflow-run-plan")
    }
}

struct WorkflowMetadataRow: View {
    let title: String
    let value: String
    init(_ title: String, _ value: String) { self.title = title; self.value = value }
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.workbenchDetail)
            Spacer(minLength: 8)
            Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
        }
        .workbenchSheetFont(WorkbenchDesign.Font.caption)
    }
}

struct WorkflowAssetIdentity: View {
    let reference: WorkflowAssetReference
    @Environment(\.dLanguageStore) private var languageStore
    var body: some View {
        WorkflowTechnicalDetails(value: "Project: " + reference.projectID.uuidString + "\nAsset: " + reference.assetID.uuidString + "\nVersion: " + reference.version.uuidString + "\nSHA-256: " + reference.sha256)

    }
}

struct WorkflowStatusBadge: View {
    let status: WorkflowStepStatus
    let comparison: WorkflowOutputComparison
    var scale: CGFloat = 1
    @Environment(\.dLanguageStore) private var languageStore
    var body: some View {
        VStack(alignment: .leading, spacing: 4 * scale) {
            HStack(spacing: 4 * scale) {
                Circle().fill(WorkflowCanvasPresentation.statusColor(status)).frame(width: 7 * scale, height: 7 * scale)
                let title = WorkflowCanvasPresentation.statusTitle(status, language: languageStore)
                Text(title).lineLimit(1).help(title)
            }
            if comparison != .matching {
                Text(WorkflowOutputComparisonText.title(comparison, language: languageStore))
                    .foregroundStyle(.orange)
                    .help(WorkflowOutputComparisonText.help(comparison, language: languageStore))
            }
        }
        .font(.system(size: 11 * scale, weight: .medium))
        .padding(.horizontal, 7 * scale).padding(.vertical, 4 * scale)
        .foregroundStyle(.workbenchPrimary)
        .background(.workbenchBlock, in: RoundedRectangle(cornerRadius: 10 * scale, style: .continuous))
    }
}

@MainActor @WorkbenchMenuBuilder
private func workflowTemplateMenu(_ entries: [WorkbenchGenerationCommand], language: UILanguageStore?) -> WorkbenchMenuRows {
    WorkbenchMenuText(workflowText(language, "workflow.start.common"))
    WorkbenchMenuForEach(Array(entries.indices), id: \.self) { i in
        if i == 4 {
            WorkbenchMenuDivider()
            WorkbenchMenuText(workflowText(language, "workflow.start.advanced"))
        }
        let item = entries[i]
        WorkbenchMenuAction(item.title, action: item.action).disabled(!item.isEnabled)
    }
}

@MainActor struct WorkflowStarters: View {
    let commands: WorkbenchCanvasCommands
    @Environment(\.dLanguageStore) private var language
    private func title(_ key: String) -> String { workflowText(language, key) }

    var body: some View {
        ViewThatFits(in: .vertical) {
            choices.fixedSize(horizontal: false, vertical: true)
            WorkbenchScrollView { choices }
        }.frame(maxWidth: 420).padding(12)
    }

    private var choices: some View {
        VStack(spacing: 8) {
            Text(workflowText(language, "workflow.canvas.empty")).font(.headline)
            card(0, "photo", "workflow.start.textToImage", "workflow.start.createPicture", "workflow.start.needsImage")
            card(1, "text.alignleft", "workflow.start.rewrite", "workflow.start.rewriteHint", "workflow.start.needsText")
            card(3, "photo.stack", "workflow.start.batch", "workflow.start.batchHint", "workflow.start.needsNone")
            HStack {
                if let blank = commands.workflow.first {
                    Button(title("workflow.start.blank"), action: blank.action).disabled(!blank.isEnabled)
                }
                WorkbenchMenu(title("workflow.start.more")) { workflowTemplateMenu(commands.templates, language: language) }
            }.buttonStyle(.link)
        }
    }

    @ViewBuilder private func card(_ index: Int, _ icon: String, _ key: String, _ detail: String, _ need: String) -> some View {
        if commands.templates.indices.contains(index) {
            let item = commands.templates[index]
            Button(action: item.action) {
                HStack(spacing: 12) {
                    Image(systemName: icon).font(.title2).frame(width: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title(key)).font(.headline)
                        Text(title(detail)).font(.body)
                        Text(title(need)).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.padding(10).contentShape(Rectangle())
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                .workbenchPanel(cornerRadius: WorkbenchDesign.Radius.panel)
                .disabled(!item.isEnabled).accessibilityIdentifier("workflow-starter-" + key)
        }
    }
}

enum WorkflowExampleChoice: String, CaseIterable, Identifiable {
    case textToImage, container, containerImages, text, image, file, template
    var id: String { rawValue }
    @MainActor func title(_ language: UILanguageStore?) -> String {
        switch self {
        case .textToImage: workflowText(language, "workflow.start.textToImage")
        case .container: workflowText(language, "workflow.example.generateSelectContinue")
        case .containerImages: workflowText(language, "workflow.example.imageSelectionAndProcessing")
        case .text: workflowText(language, "workflow.start.rewrite")
        case .image: workflowText(language, "workflow.example.completeImageWorkflow")
        case .file: workflowText(language, "workflow.example.imageFiles")
        case .template: workflowText(language, "workflow.example.twoInputTemplate")
        }
    }
}

/// A small, view-owned target: inspection never changes it, and it is never serialized.
enum WorkflowRunEndpoint {
    static func resolve(_ chosen: UUID?, ids: [UUID], sources: Set<UUID>) -> UUID? {
        if let chosen, ids.contains(chosen) { return chosen }
        let ends = ids.filter { !sources.contains($0) }
        return ends.count == 1 ? ends.first : nil
    }
}

struct WorkflowRunTarget: Equatable {
    struct Context: Equatable {
        let owner: ObjectIdentifier
        let project: UUID?
        let instance: UUID?
        let root: UUID?
        let graph: UUID?
        let path: [WorkflowBodyLocation]
        @MainActor init(_ controller: WorkflowController) {
            owner = ObjectIdentifier(controller); project = controller.projectID; instance = controller.projectInstanceID
            root = controller.rootGraph?.id; graph = controller.graph?.id; path = controller.bodyPath
        }
    }
    let context: Context
    let nodeID: UUID
    @MainActor func isCurrent(in controller: WorkflowController) -> Bool {
        context == Context(controller) && controller.graph?.nodes.contains { $0.id == nodeID } == true
    }
}

struct WorkflowRunPreview: Identifiable {
    let id = UUID()
    let target: WorkflowRunTarget
    let only: Bool
    let lines: [String]
    let graph: WorkflowGraph?
    let tools: [WorkflowToolDefinition]
    let defaults: [String: String]
    var nodeID: UUID { target.nodeID }
    @MainActor init(controller: WorkflowController, nodeID: UUID, only: Bool, lines: [String]) {
        target = .init(context: .init(controller), nodeID: nodeID); self.only = only; self.lines = lines
        graph = controller.rootGraph; tools = controller.tools; defaults = controller.services.capturedModelDefaults()
    }
    @MainActor func isCurrent(in controller: WorkflowController) -> Bool {
        target.isCurrent(in: controller) && graph == controller.rootGraph && tools == controller.tools
            && defaults == controller.services.capturedModelDefaults() && controller.canEditCanvas && !controller.isRunning
            && (try? controller.plan(target: nodeID, only: only)) == lines
    }
}

enum WorkflowObjectSelection {
    static func nodes(in graph: WorkflowGraph?, single: UUID?, multiple: Set<UUID>, connection: UUID?) -> [WorkflowNode] {
        guard connection == nil, let graph else { return [] }
        let many = graph.nodes.filter { multiple.contains($0.id) }
        if !many.isEmpty { return many }
        if let selected = graph.nodes.first(where: { $0.id == single }) { return [selected] }
        return many
    }
}

public enum WorkflowCanvasLibraryMode: Hashable {
    case nodes, programs, assets, text, image, video, audio, data, results
    var resourceCategory: WorkflowResourceCategory? {
        switch self { case .assets,.results: .all; case .text: .text; case .image: .image; case .video: .video; case .audio: .audio; case .data: .data; default:nil }
    }
}

enum WorkflowCanvasLayoutPolicy {
    static let minimumVisibleWidth: CGFloat = 760
    static let minimumVisibleHeight: CGFloat = 500
    static let minimumWorkspaceWidth: CGFloat = 760
    static let libraryWidth: CGFloat = WorkbenchSidebarLayout.trailingWidth
    static let inspectorWidth: CGFloat = WorkbenchSidebarLayout.leadingWidth
    static let canvasMinimumWidth: CGFloat = 360
    static let nodeWidth: CGFloat = 240
    static func width(_ id: UUID, in graph: WorkflowGraph) -> CGFloat {
        guard let node = graph.nodes.first(where: { $0.id == id }), WorkflowAssetContainer.isContainer(node.operationID) else { return nodeWidth }
        return CGFloat(min(1200, max(300, graph.layout.first(where: { $0.nodeID == id })?.width ?? 360)))
    }
    static func containerHeight(_ id: UUID, in graph: WorkflowGraph) -> CGFloat {
        CGFloat(min(1000, max(280, graph.layout.first(where: { $0.nodeID == id })?.height ?? 360)))
    }
    static let zoomRange: ClosedRange<CGFloat> = 0.05...4.0

    static func usesHorizontalPanelScroll(width: CGFloat) -> Bool { false }

    static func visiblePanels(width: CGFloat, library: Bool, inspector: Bool,
                              preferLibrary: Bool) -> (library: Bool, inspector: Bool) {
        (library, inspector) // Overlay visibility does not depend on remaining center width.
    }

    static func clampedZoom(_ value: CGFloat) -> CGFloat {
        min(zoomRange.upperBound, max(zoomRange.lowerBound, value))
    }

    static func clampedInteractiveZoom(_ value: CGFloat, current: CGFloat) -> CGFloat {
        guard value.isFinite else { return current }
        return min(zoomRange.upperBound, max(min(zoomRange.lowerBound, current), value))
    }

    static func sliderZoomRange(current: CGFloat) -> ClosedRange<CGFloat> {
        min(zoomRange.lowerBound, current)...zoomRange.upperBound
    }

    static func restoredZoom(_ value: CGFloat) -> CGFloat {
        guard value.isFinite, value > 0 else { return 1 }
        return min(zoomRange.upperBound, value)
    }

    static func fallbackPosition(index: Int) -> CGPoint {
        CGPoint(x: 170 + CGFloat(index % 4) * 300,
                y: 130 + CGFloat(index / 4) * 250)
    }
}

enum WorkflowCanvasPresentation {
    static func allowsMutation(readOnlyReason: String?) -> Bool { readOnlyReason == nil }

    /// Plan output is an opaque controller-owned display value. Never classify or parse it here.
    static func planLines(_ lines: [String]) -> [String] { lines }

    @MainActor static func kind(_ kind: WorkflowDataKind, language: UILanguageStore?) -> String {
        workflowText(language, "workflow.kind.\(kind.rawValue)", fallback: kind.rawValue)
    }

    /// A readable summary only; the full kinds remain the compatibility contract.
    @MainActor static func portSummary(_ port: WorkflowPortDefinition, language: UILanguageStore?) -> String {
        let count = Set(port.kinds).count
        let types: String
        if Set(port.kinds) == Set(WorkflowDataKind.allCases) {
            types = workflowText(language, "workflow.port.anySupported")
        } else if count > 3 {
            types = workflowText(language, "workflow.port.typeCount", arguments: ["count": String(count)])
        } else {
            return portDetail(port, language: language)
        }
        let requirement = workflowText(language, port.required ? "workflow.port.required" : "workflow.port.optional", fallback: port.required ? "必选" : "可选")
        return workflowText(language, "workflow.port.detail", arguments: ["kinds": types, "requirement": requirement])
    }

    @MainActor static func portDetail(_ port: WorkflowPortDefinition, language: UILanguageStore?) -> String {
        let kinds = port.kinds.map { kind($0, language: language) }.joined(separator: "/")
        let requirement = port.required
            ? workflowText(language, "workflow.port.required")
            : workflowText(language, "workflow.port.optional")
        return workflowText(
            language,
            "workflow.port.detail",
            fallback: "{kinds} · {requirement}",
            arguments: ["kinds": kinds, "requirement": requirement]
        )
    }

    @MainActor static func operationTitle(
        _ definition: WorkflowOperationDefinition,
        language: UILanguageStore?
    ) -> String {
        return workflowText(language, "workflow.operation.\(definition.id).title", fallback: definition.title)
    }

    @MainActor static func operationDetail(
        _ definition: WorkflowOperationDefinition,
        language: UILanguageStore?
    ) -> String {
        workflowText(language, "workflow.operation.\(definition.id).detail", fallback: definition.detail)
    }

    /// The executor publishes a temporary review value outside declared ports.
    /// Declared labels, including a custom tool's own "preview" output, win.
    @MainActor static func resultTitle(node: WorkflowNode, definition: WorkflowOperationDefinition?,
                                       port: String, status: WorkflowStepStatus, language: UILanguageStore?) -> String {
        let declared = definition?.outputs.first { $0.id == port }
        if port == "preview", declared == nil, status == .waiting || status == .rejected,
           let interaction = definition?.interaction,
           [.textReview, .candidateReview, .containerReview].contains(interaction) {
            return workflowText(language, "baseline02.library.preview")
        }
        return portTitle(operationID: node.operationID, portID: port, fallback: declared?.title ?? port,
                         input: false, language: language)
    }

    @MainActor static func portTitle(
        operationID: String,
        port: WorkflowPortDefinition,
        input: Bool,
        language: UILanguageStore?
    ) -> String {
        portTitle(operationID: operationID, portID: port.id, fallback: port.title,
                  input: input, language: language)
    }

    @MainActor static func portTitle(
        operationID: String,
        portID: String,
        fallback: String,
        input: Bool,
        language: UILanguageStore?
    ) -> String {
        // A published tool's ports belong to its exact version's interface.
        // Common IDs such as "input" must not overwrite its registered labels.
        if operationID == "d.control.invoke" { return fallback }
        let direction = input ? "input" : "output"
        return workflowText(
            language,
            "workflow.operation.\(operationID).\(direction).\(portID)",
            fallback: fallback
        )
    }

    @MainActor static func statusTitle(_ status: WorkflowStepStatus, language: UILanguageStore?) -> String {
        workflowText(language, "workflow.stepStatus.\(status.rawValue)", fallback: status.title)
    }

    static func connectionIdentity(_ connection: WorkflowConnection) -> String {
        "\(connection.sourceNode.uuidString.prefix(8)).\(connection.sourcePort)"
    }

    static func canResume(_ status: WorkflowStepStatus) -> Bool {
        [.waiting, .interrupted, .saving, .partial, .failed].contains(status)
    }

    static func statusColor(_ status: WorkflowStepStatus) -> Color {
        switch status {
        case .completed: .green
        case .running, .saving: .blue
        case .waiting, .partial: .orange
        case .failed, .rejected: .red
        case .cancelling, .cancelled, .interrupted: .secondary
        case .queued: .gray
        }
    }
}

/// Runtime events are scoped by the owning controller. Do not promote
/// progress text from another job or infer a phase from elapsed time.
@MainActor func executionStageText(_ value: WorkflowCallActivity?, language: UILanguageStore?) -> String? {
    guard let value, !value.finished else { return nil }
    switch value.stage {
    case "waitingForRelease", "queued", "cancelling", "releasing", "verifyingModel",
         "loadingModel", "loadingTextEncoder", "tokenizing", "preparingContext",
         "loadingTransformer", "loadingVAE", "decoding", "publishing", "awaitingLowMemoryDecision":
        return workspaceText(language, "phase." + value.stage)
    case "reasoning": return workflowText(language, "chat.phase.reasoning")
    case "generatingRaw", "generating": return workflowText(language, "chat.phase.generating")
    case "denoising":
        guard let index = value.candidateIndex, let count = value.candidateCount else {
            return workspaceText(language, "phase.denoising")
        }
        return workflowProgressText(.init("generatingCandidate", [
            "index": String(index), "count": String(count)
        ]), language: language)
    default: return nil
    }
}


@MainActor func workflowProgressText(_ message: WorkflowProgressMessage, language: UILanguageStore?) -> String {
    switch message.code {
    case "videoLoading": return workspaceText(language, "phase.loadingModel")
    case "videoDecoding": return workflowText(language, "workflow.progress.videoDecoding")
    case "videoWriting": return workflowText(language, "workflow.progress.videoWriting")
    case "steps": return message.steps ?? workspaceText(language, "phase.running")
    case "lowMemorySteps":
        return QuickRunStatus.lowMemory(workspaceText(language, "phase.lowMemoryExecution"), progress: message.steps ?? "")
    default: break
    }
    if message.code.hasPrefix("phase.") { return workspaceText(language, message.code) }
    return workflowText(language, "workflow.progress." + message.code, arguments: message.arguments)
}

extension EnvironmentValues {
    @Entry var workbenchNavigationSource: WorkflowNavigationSource?
}

/// The retained canvas owns the commands. Its window header reads that same
/// provider even when keyboard focus belongs to a sidebar editor.
@MainActor @Observable final class WorkflowNavigationSource {
    @ObservationIgnored var owner: ObjectIdentifier?
    var commands: WorkbenchCanvasCommands?
}

struct WorkbenchWindowWorkflowNavigation: View {
    let controller: WorkflowController?
    let source: WorkflowNavigationSource
    let scope: WorkbenchCommandScope
    let active: Bool
    @Environment(\.workbenchMenuContext) private var menuContext
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        if let controller, let commands = source.commands, commands.scope?.window === scope.window,
           commands.controllerID == ObjectIdentifier(controller) {
            WorkbenchWorkflowNavigation(controller: controller, commands: commands)
                .environment(\.workbenchMenuContext, [menuContext, commands.navigationContextID, active ? "visible" : "hidden"].joined(separator: ":"))
        } else {
            let name = controller?.rootGraph?.name ?? workflowText(language, "workflow.toolbar.noGraph")
            Text(name).lineLimit(1).help(name).frame(maxWidth: .infinity, minHeight: WorkbenchDesign.Height.control)
        }
    }
}

struct WorkbenchWorkflowNavigation: View {
    let controller: WorkflowController
    let commands: WorkbenchCanvasCommands
    @Environment(\.dLanguageStore) private var languageStore
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var navigationScheme
    var body: some View {
        let name = controller.rootGraph?.name ?? workflowText(languageStore, "workflow.toolbar.noGraph")
        let state = controller.savePresentation
        let status = workflowText(languageStore, "workflow.management." + state)
        let ink = displayPreferences.resolvedAppearance.palette(for: navigationScheme).foregroundColor
        let original = controller.rootGraph.map { $0.id == controller.presentationEditingOriginalID } == true
        let copy = !original && controller.presentationCopySourceID != nil
        let originDescription: String? = original ? consistencyText(languageStore, "copy.copyOnEdit") : copy ? workflowText(languageStore, "workspace.editingCopy") : nil
        return HStack(spacing: WorkbenchDesign.Space.segmentGap) {
            WorkbenchMenu(name) {
                if let save = commands.save {
                    WorkbenchMenuAction(save.title, action: save.action).keyboardShortcut("s").disabled(!save.isEnabled)
                }
                if state == "failed", let retry = commands.retrySave {
                    WorkbenchMenuAction(CommonText.retrySaving.text(languageStore), action: retry.action).disabled(!retry.isEnabled)
                }
                WorkbenchMenuDivider()
                WorkbenchSubmenu(workflowText(languageStore, "workflow.management.switch")) {
                    WorkbenchMenuForEach(Array(commands.workflowChoices.indices), id: \.self) { i in
                        let item = commands.workflowChoices[i]
                        WorkbenchMenuAction(item.command.title, checked: item.selected, action: item.command.action).disabled(!item.command.isEnabled)
                    }
                }
                WorkbenchMenuDivider()
                if let new = commands.workflow.first { WorkbenchMenuAction(new.title, action: new.action).disabled(!new.isEnabled) }
                WorkbenchSubmenu(consistencyText(languageStore, "menu.flow.templates")) {
                    workflowTemplateMenu(commands.templates, language: languageStore)
                }
                WorkbenchMenuDivider()
                WorkbenchMenuForEach(Array(commands.workflow.dropFirst().indices), id: \.self) { i in
                    let item = commands.workflow[i]
                    WorkbenchMenuAction(item.title, action: item.action).disabled(!item.isEnabled)
                        .help(i == 1 ? workflowText(languageStore, "workflow.management.interfaceHelp") : i == 2 ? layoutText(languageStore, "exportHelp") : commands.documentDescription ?? layoutText(languageStore, "noDocument"))
                }
                WorkbenchMenuDivider()
                if let create = commands.createCustomNode {
                    WorkbenchMenuAction(create.title, action: create.action).disabled(!create.isEnabled)
                }
                if let manage = commands.manageNodes {
                    WorkbenchMenuAction(manage.title, action: manage.action).disabled(!manage.isEnabled)
                }
            } label: {
                HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                    if original || copy { Image(systemName: original ? "lock" : "doc.on.doc").font(.system(size: WorkbenchDesign.Icon.compactAction)) }
                    Text(name).font(.body.weight(.semibold)).lineLimit(1).help(name)
                    Group {
                        switch state {
                        case "saved": Image(systemName: "checkmark").font(.system(size: WorkbenchDesign.Icon.small)).foregroundStyle(ink.opacity(WorkbenchDesign.Ink.saved))
                        case "unsaved": Circle().fill(.orange).frame(width: WorkbenchDesign.Icon.statusDot, height: WorkbenchDesign.Icon.statusDot)
                        case "saving": ProgressView().controlSize(.mini)
                        case "failed": Image(systemName: "exclamationmark.circle.fill").font(.system(size: WorkbenchDesign.Icon.compactAction)).foregroundStyle(.red)
                        default: EmptyView()
                        }
                    }.accessibilityLabel(status).accessibilityValue(status).accessibilityIdentifier("workflow-save-status")
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: WorkbenchDesign.Icon.chevron))
                }.padding(.leading, WorkbenchDesign.Space.contentInset).padding(.trailing, WorkbenchDesign.Space.labelInset).frame(maxWidth: .infinity).frame(height: WorkbenchDesign.Height.control)
                    .background(ink.opacity(WorkbenchDesign.Ink.hover), in: WorkbenchControlShape.capsule)
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                .accessibilityIdentifier("workflow-management-menu").accessibilityValue(status)
                .help([name, status, originDescription].compactMap { $0 }.joined(separator: " · "))
            if state == "failed", let retry = commands.retrySave {
                Button(action: retry.action) {
                    Image(systemName: "arrow.clockwise").frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control)
                        .background(ink.opacity(WorkbenchDesign.Ink.focusedChannel), in: WorkbenchControlShape.circle)
                }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).disabled(!retry.isEnabled)
                    .accessibilityLabel(retry.title).help(retry.title).accessibilityIdentifier("workflow-save-retry")
            }
        }.frame(width: WorkbenchDesign.Shell.navContextWidth, height: WorkbenchDesign.Height.control)
    }

}
