import AppKit
import CoreTransferable
import DWorkbench
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct WorkflowNodeToolbarAnchor: PreferenceKey {
    struct Payload {
        let bounds: Anchor<CGRect>
        let content: AnyView
    }
    static var defaultValue: Payload? { nil }
    static func reduce(value: inout Payload?, nextValue: () -> Payload?) {
        if let next = nextValue() { value = next }
    }
}

struct WorkflowFilterInspectorProjection: Equatable {
    let nodeID: UUID
    let graphID: UUID
    let projectID: UUID?
    let instanceID: UUID?
    let presentation: WorkflowContainerPresentation

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.nodeID == rhs.nodeID && lhs.graphID == rhs.graphID && lhs.projectID == rhs.projectID
            && lhs.instanceID == rhs.instanceID && lhs.presentation === rhs.presentation
    }
}

struct WorkflowFilterInspectorProjectionKey: PreferenceKey {
    static var defaultValue: WorkflowFilterInspectorProjection? { nil }
    static func reduce(value: inout WorkflowFilterInspectorProjection?, nextValue: () -> WorkflowFilterInspectorProjection?) {
        if let next = nextValue() { value = next }
    }
}

private struct WorkflowNodeNotice: ViewModifier {
    let scale: CGFloat
    let palette: WorkbenchPalette
    @Environment(\.chatDisplayPreferences) private var preferences

    func body(content: Content) -> some View {
        let ratio = CGFloat(preferences.textPointSize) / WorkbenchDesign.Font.body
        content.font(.system(size: WorkbenchDesign.Font.caption * scale * ratio)).lineHeight(.exact(points: WorkbenchDesign.Workflow.captionLineHeight * scale * ratio))
            .padding(.vertical, WorkbenchDesign.Space.captionInset * scale).padding(.horizontal, WorkbenchDesign.Space.block * scale)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.ink(WorkbenchDesign.Ink.block), in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block * scale))
    }
}

/// The capsule, the context click and the inspector resolve this same command tree.
@MainActor struct WorkflowNodeMenu {
    let controller: WorkflowController
    let node: WorkflowNode
    let scope: WorkflowCanvasScope
    let definition: WorkflowOperationDefinition?
    let readOnly: Bool
    let languageStore: UILanguageStore?
    let onPlan: (UUID, Bool) -> Void
    let onSetRunTarget: (UUID) -> Void
    let onPlanRange: ((UUID, Int) -> Void)?
    let onViewResults: ((UUID) -> Void)?
    let onQuickUse: ((WorkflowNode) -> Void)?
    let onInspect: (UUID) -> Void
    let onViewInternals: ((WorkflowToolReference) -> Void)?

    func rows(container: WorkbenchMenuRows? = nil) -> WorkbenchMenuRows {
        commandRows(container: container).validation {
            scope.isCurrent(in: controller) && controller.graph?.nodes.contains(node) == true
        }
    }

    @WorkbenchMenuBuilder private func commandRows(container: WorkbenchMenuRows?) -> WorkbenchMenuRows {
        WorkbenchMenuAction(consistencyText(languageStore, "menu.node.properties"), id: "node.properties") {
            if scope.isCurrent(in: controller) { onInspect(node.id) }
        }.featureHelp("MENU-NODE-PROPERTIES", language: languageStore)
        WorkbenchMenuAction(consistencyText(languageStore, "menu.node.results"), id: "node.results") {
            if scope.isCurrent(in: controller) { onViewResults?(node.id) }
        }.featureHelp("MENU-NODE-RESULTS", language: languageStore).disabled(onViewResults == nil)
        if case .invoke(let reference) = node.control, let onViewInternals {
            WorkbenchMenuAction(workflowText(languageStore, "workflow.node.viewInternals"), id: "node.internals") {
                onViewInternals(reference)
            }.help(workflowText(languageStore, "canvas.tool.fixedTitle"))
        }
        WorkbenchMenuDivider()
        WorkbenchMenuAction(CommonText.reviewPlanAndRun.text(languageStore), id: "node.plan") {
            if scope.isCurrent(in: controller) { onPlan(node.id, false) }
        }.disabled(readOnly || definition == nil)
        WorkbenchSubmenu(consistencyText(languageStore, "menu.node.scope"), id: "node.scope") {
            WorkbenchMenuAction(CommonText.runThroughNode.text(languageStore), id: "node.through") { if scope.isCurrent(in: controller) { onPlan(node.id, false) } }.featureHelp("MENU-NODE-THROUGH", language: languageStore).disabled(readOnly || definition == nil)
            WorkbenchMenuAction(CommonText.runOnlyNode.text(languageStore), id: "node.only") { if scope.isCurrent(in: controller) { onPlan(node.id, true) } }.featureHelp("MENU-NODE-ONLY", language: languageStore).disabled(readOnly || definition == nil)
            WorkbenchMenuAction(CommonText.rerunFromNode.text(languageStore), id: "node.from") { if scope.isCurrent(in: controller) { onPlanRange?(node.id, 2) } }.help(workflowText(languageStore, "workflow.node.rerunFromHereHelp")).disabled(readOnly || definition == nil || onPlanRange == nil || !controller.bodyPath.isEmpty)
            WorkbenchMenuAction(CommonText.continueAfterNode.text(languageStore), id: "node.after") { if scope.isCurrent(in: controller) { onPlanRange?(node.id, 3) } }.help(workflowText(languageStore, "workflow.node.continueAfterHelp")).disabled(readOnly || definition == nil || onPlanRange == nil || !controller.bodyPath.isEmpty)
        }.featureHelp("MENU-NODE-SCOPE", language: languageStore)
        WorkbenchMenuAction(workflowText(languageStore, "workflow.run.setTarget"), id: "node.target") {
            if scope.isCurrent(in: controller) { onSetRunTarget(node.id) }
        }.disabled(readOnly || definition == nil)
        WorkbenchMenuDivider()
        WorkbenchMenuAction(workflowText(languageStore, controller.selectedNodeIDs.contains(node.id) ? "workflow.selection.remove" : "workflow.language.selection", fallback: controller.selectedNodeIDs.contains(node.id) ? "移出当前选择" : "加入当前选择"), id: "node.select") {
            guard scope.isCurrent(in: controller) else { return }
            if controller.selectedNodeIDs.contains(node.id) { controller.selectedNodeIDs.remove(node.id) }
            else { controller.selectedNodeIDs.insert(node.id) }
            controller.selectedNodeID = controller.selectedNodeIDs.count == 1 ? controller.selectedNodeIDs.first : nil
        }
        if let definition, !WorkflowAssetContainer.isContainer(node.operationID), definition.outputs.contains(where: { $0.kinds.count == 1 && $0.kinds != [.receipt] }) {
            WorkbenchSubmenu(workflowText(languageStore, "container.addPreview"), id: "node.previewContainer") {
                WorkbenchMenuForEach(definition.outputs, id: \.id) { port in
                    WorkbenchMenuAction(WorkflowCanvasPresentation.portTitle(operationID: node.operationID, port: port, input: false, language: languageStore)) {
                        guard scope.isCurrent(in: controller), let target = controller.canvasInsertionTarget() else { return }
                        do { try controller.addPreviewContainer(after: node.id, port: port.id, target: target) }
                        catch { controller.reportIssue(.init(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                    }.disabled(readOnly || port.kinds.count != 1 || port.kinds == [.receipt])
                }
            }
        }
        WorkbenchMenuDivider()
        WorkbenchMenuAction(CommonText.duplicate.text(languageStore), id: "node.copy") {
            guard scope.isCurrent(in: controller), controller.graph?.nodes.contains(node) == true, controller.canEditCanvas, !readOnly else { return }
            controller.selectedNodeID = node.id
            controller.copySelected()
        }.disabled(readOnly || !controller.canEditCanvas)
        if let onQuickUse, definition?.modelKind != nil {
            WorkbenchMenuAction(CommonText.useSettingsInQuickGeneration.text(languageStore), id: "node.quickUse") {
                if scope.isCurrent(in: controller), controller.graph?.nodes.contains(node) == true { onQuickUse(node) }
            }
        }
        if let container {
            WorkbenchMenuDivider()
            container
        }
        WorkbenchMenuDivider()
        WorkbenchMenuAction(CommonText.deleteNode.text(languageStore), role: .destructive, id: "node.delete") {
            guard scope.isCurrent(in: controller), let target = controller.canvasInsertionTarget() else { return }
            controller.deleteNode(id: node.id, target: target)
        }.featureHelp("MENU-NODE-DELETE", language: languageStore).disabled(readOnly || !controller.canEditCanvas)
    }
}

struct WorkflowNodeCard: View {
    @State private var containerPresentation = WorkflowContainerPresentation()
    @State private var resizePreview: CGSize?
    @State private var resizeTarget: WorkflowCanvasInsertionTarget?
    private var isContainer: Bool { WorkflowAssetContainer.isContainer(node.operationID) }
    private var cardWidth: CGFloat { WorkflowCanvasLayoutPolicy.width(node.id, in: graph) }
    private var cardHeight: CGFloat {
        if graph.layout.first(where: { $0.nodeID == node.id })?.height == nil,
           containerPresentation.rows.count == 1, containerPresentation.rows.first?.value?.kind == .audio {
            return node.operationID == WorkflowAssetContainer.filterID ? 320 : 300
        }
        return WorkflowCanvasLayoutPolicy.containerHeight(node.id, in: graph)
    }
    @Environment(\.workbenchModelReadiness) private var modelReadiness
    @Environment(\.workflowPrepareNode) private var prepareNode
    @Environment(\.workflowPreparingModels) private var preparingModels
    let controller: WorkflowController
    var scale: CGFloat = 1
    let graph: WorkflowGraph
    let scope: WorkflowCanvasScope
    let node: WorkflowNode
    let definition: WorkflowOperationDefinition?
    @Binding var pendingConnection: WorkflowPendingConnection?
    let tool: WorkflowCanvasTool
    let pointerPresentation: WorkflowCanvasPointerPresentation
    let pendingConnectionScope: WorkflowCanvasScope?
    let readOnly: Bool
    let selected: Bool
    let soleSelection: Bool
    let inspecting: Bool
    let runTarget: Bool
    let onPlan: (UUID, Bool) -> Void
    let onSetRunTarget: (UUID) -> Void
    let onPlanRange: ((UUID, Int) -> Void)?
    let onViewResults: ((UUID) -> Void)?
    let onQuickUse: ((WorkflowNode) -> Void)?
    let onBindAsset: (UUID, UUID?, UUID, UUID) -> Bool
    let onInspect: (UUID) -> Void
    let onChooseModel: (UUID) -> Void
    let editText: (UUID) -> Void
    let onViewInternals: ((WorkflowToolReference) -> Void)?
    let selectionMenu: (() -> WorkbenchMenuRows)?
    let selectForMenu: () -> Void
    let portVisible: (WorkflowPortIdentity, CGPoint) -> Bool
    let onSelectPort: (WorkflowPortIdentity) -> Void
    let onPortDrag: (WorkflowPortIdentity, CGSize) -> Void
    let onPortDragEnd: (WorkflowPortIdentity?) -> Void
    @Environment(\.dLanguageStore) private var languageStore
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var colorScheme
    private var collapsed: Bool { controller.graph?.layout.first(where: { $0.nodeID == node.id })?.collapsed == true }

    private var modelIdentity: String {
        guard definition?.modelKind != nil else { return "" }
        return controller.modelSelection(for: node)?.identity ?? ""
    }
    private var modelNotReady: Bool { definition?.modelKind != nil && modelReadiness[modelIdentity] != .available }
    private var downloadEntry: ModelCatalogEntry? {
        guard node.parameters["modelID"]?.string?.isEmpty == false else { return nil }
        return ModelLibraryModel.nodeDownloadEntry(operationID: node.operationID, identity: modelIdentity,
            catalog: (try? ModelCatalog.entries()) ?? [])
    }
    var body: some View {
        #if DEBUG
        let _ = WorkflowCanvasUpdateProbe.nodeBody?(node.id)
        #endif
        // Share only this render's command tree. Each subsequent body still
        // captures the current owner, scope, language and admission state.
        #if DEBUG
        let _ = WorkflowCanvasUpdateProbe.nodeMenuBuild?(node.id)
        #endif
        let commands = WorkflowNodeMenu(controller: controller, node: node, scope: scope, definition: definition,
            readOnly: readOnly, languageStore: languageStore, onPlan: onPlan, onSetRunTarget: onSetRunTarget,
            onPlanRange: onPlanRange, onViewResults: onViewResults, onQuickUse: onQuickUse, onInspect: onInspect,
            onViewInternals: onViewInternals)
        if isContainer {
            WorkflowAssetContainerView(controller: controller, node: node, scale: scale, presentation: containerPresentation)
                .providingNodeChrome { actions, enlarge in
                    AnyView(plate(menu: commands.rows(container: actions), enlargement: enlarge))
                }
        } else {
            plate(menu: commands.rows(), enlargement: nil)
        }
    }

    private var palette: WorkbenchPalette { displayPreferences.resolvedAppearance.palette(for: colorScheme) }

    private func nodeFont(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * scale * CGFloat(displayPreferences.textPointSize) / WorkbenchDesign.Font.body, weight: weight)
    }

    private var collapsedModelTitle: String? {
        guard collapsed, let definition, definition.modelKind != nil, !modelIdentity.isEmpty else { return nil }
        if let descriptor = modelDescriptor { return ModelNodeUILocalization.display(descriptor, language: languageStore).title }
        return WorkbenchModelCard.selectedName(definition: definition, modelID: modelIdentity,
            choices: controller.modelChoices, language: languageStore) ?? modelIdentity
    }

    private var subtitle: String {
        guard definition?.modelKind != nil else { return identitySummary }
        let choice = controller.modelSelection(for: node)
        let status = choice?.blockerCode.map { workflowText(languageStore, $0) }
            ?? (choice?.isAutomatic == true ? workflowText(languageStore, "memory.automatic") : "")
        let specification = ModelSpecificationPresentation(descriptor: modelDescriptor, language: languageStore)
        return [status, modelDescriptor.map { ModelNodeUILocalization.title($0, language: languageStore) } ?? modelIdentity, specification.precisionValue, specification.parameterValue]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func plate(menu: WorkbenchMenuRows, enlargement: AnyView?) -> some View {
        let container = WorkflowAssetContainerView(controller: controller, node: node, scale: scale, height: cardHeight - WorkbenchDesign.Workflow.containerHeaderReserve, presentation: containerPresentation, compactNode: true)
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap * scale) {
            HStack(spacing: 6 * scale) {
                Group {
                    Button { if scope.isCurrent(in: controller) { controller.toggleCollapsed(node.id) } } label: {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 12 * scale)).frame(width: 28 * scale, height: 28 * scale)
                    }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).workflowNodeControl(node.id)
                        .accessibilityLabel(workflowText(languageStore, collapsed ? "container.expand" : "container.collapse"))
                }.disabled(readOnly)
                VStack(alignment: .leading, spacing: scale) {
                    let title = WorkflowHumanPresentation.name(node, in: graph.nodes, language: languageStore)
                    if let modelName = collapsedModelTitle, let definition {
                        let choice = controller.modelSelection(for: node)
                        let function = choice?.blockerCode.map { workflowText(languageStore, $0) }
                            ?? (choice?.isAutomatic == true ? workflowText(languageStore, "memory.automatic") :
                                WorkflowCanvasPresentation.operationTitle(definition, language: languageStore))
                        let precision = ModelSpecificationPresentation(descriptor: modelDescriptor, language: languageStore).precisionValue
                        ViewThatFits(in: .vertical) {
                            VStack(alignment: .leading, spacing: 0) {
                                let detail = ModelNodeUILocalization.remainder(function, below: modelName)
                                Text(modelName).font(nodeFont(WorkbenchDesign.Font.body, weight: .semibold)).lineLimit(detail.isEmpty ? 2 : 1)
                                if !detail.isEmpty {
                                    Text(detail).font(nodeFont(WorkbenchDesign.Font.caption)).foregroundStyle(palette.secondaryColor).lineLimit(1)
                                }
                            }.fixedSize(horizontal: false, vertical: true)
                            Text(modelName).font(nodeFont(WorkbenchDesign.Font.body, weight: .semibold)).lineLimit(1)
                        }
                        .help([function, modelName, precision].filter { !$0.isEmpty }.joined(separator: " · "))
                    } else {
                        Text(title).font(nodeFont(WorkbenchDesign.Font.body, weight: .semibold)).lineLimit(2).help(title)
                    }
                    if definition?.modelKind != nil && modelIdentity.isEmpty {
                        Button {
                            if scope.isCurrent(in: controller) { onChooseModel(node.id) }
                        } label: { Text(workflowText(languageStore, "workflow.start.noModel")) }.buttonStyle(.link).font(nodeFont(WorkbenchDesign.Font.caption))
                            .disabled(!controller.canEditCanvas).workflowNodeControl(node.id)
                    } else if !collapsed {
                        let detail = definition?.modelKind == nil ? subtitle : ModelNodeUILocalization.remainder(subtitle, below: title)
                        if !detail.isEmpty {
                            Text(detail).font(nodeFont(WorkbenchDesign.Font.caption)).foregroundStyle(palette.secondaryColor)
                                .lineLimit(2).help(subtitle)
                        }
                    }
                }.allowsHitTesting(collapsedModelTitle != nil || (definition?.modelKind != nil && modelIdentity.isEmpty))
                Spacer(minLength: 0)
                if let status = controller.presentationStatus(for: node.id) {
                    let live = (status.status == .running || status.status == .cancelling)
                        && controller.activePresentationRun?.steps.contains {
                            $0.node.id == node.id && $0.status == status.status
                        } == true
                    Group {
                        if live {
                            // The node retains its header width. Draw its live label in viewport coordinates.
                            WorkflowStatusBadge(status: status.status, comparison: .matching, scale: scale)
                                .fixedSize().hidden().accessibilityHidden(true)
                                .anchorPreference(key: WorkflowLiveStepAnchor.self, value: .bounds) {
                                    [.init(id: node.id, status: status.status, scale: scale, bounds: $0)]
                                }
                        } else {
                            WorkflowStatusBadge(status: status.status, comparison: .matching, scale: scale)
                        }
                    }
                        .frame(maxWidth: 92 * scale)
                        .help(WorkflowCanvasPresentation.statusTitle(status.status, language: languageStore))
                        .allowsHitTesting(false)
                }
                if !collapsed, let enlargement { enlargement }
            }.padding(.vertical, WorkbenchDesign.Space.segmentGap * scale).padding(.horizontal, WorkbenchDesign.Space.iconLabelGap * scale)
                .frame(height: WorkflowNodePortLayout.titleHeight * scale)
                .padding(.horizontal, WorkbenchDesign.Space.block * scale)
            if let definition {
                portGrid(definition)
            }
            if !collapsed, let definition, definition.inputs.isEmpty,
               definition.outputs.contains(where: { $0.kinds.contains(.text) }),
               let value = node.parameters["text"]?.string, !value.isEmpty {
                Button {
                    if scope.isCurrent(in: controller) { editText(node.id) }
                } label: {
                    Text(value).lineLimit(3).multilineTextAlignment(.leading)
                        .font(nodeFont(WorkbenchDesign.Font.body))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, WorkbenchDesign.Space.block * scale)
                }.workflowNodeControl(node.id).disabled(readOnly)
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
            }
            if let status = controller.presentationStatus(for: node.id), status.comparison != .matching {
                Text(WorkflowOutputComparisonText.title(status.comparison, language: languageStore))
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(WorkflowNodeNotice(scale: scale, palette: palette))
                    .padding(.horizontal, WorkbenchDesign.Space.block * scale)
                    .help(WorkflowOutputComparisonText.help(status.comparison, language: languageStore))
                    .allowsHitTesting(false)
            }
            if isContainer && collapsed {
                Text(containerCollapsedSummary).font(.system(size: 10 * scale)).foregroundStyle(.workbenchDetail)
                    .lineLimit(2).padding(.horizontal, 12 * scale).frame(height: 28 * scale).allowsHitTesting(false)
            }
            if isContainer && !collapsed {
                container
            }
            if !collapsed {
                VStack(alignment: .leading, spacing: 5 * scale) {
                    if runTarget {
                        Image(systemName: "flag.fill").font(.system(size: 10 * scale)).foregroundStyle(.tint)
                            .help(workflowText(languageStore, "semantics.nextRunTarget"))
                            .accessibilityLabel(workflowText(languageStore, "semantics.nextRunTarget"))
                    }
                    WorkflowNodeActivityView(state: controller.services.activity, nodeID: node.id, graphID: graph.id, scale: scale, showsElapsed: !isContainer)
                    if CreativeProgramGroup.group(for: node.operationID) != nil,
                       let request = CreativeSystemComponent.request(for: node, controller: controller) {
                        CreativeSystemButton(request: request, nodeID: node.id) {
                            !readOnly && scope.isCurrent(in: controller) && controller.canEditCanvas
                        }.id(request)
                    }
                    WorkflowModelPreparationView(identity: modelIdentity, scale: scale,
                        fallbackReady: controller.modelSelection(for: node)?.blocker == nil && modelReadiness[modelIdentity] == .available,
                        onPrepare: !collapsed && downloadEntry != nil && prepareNode != nil ? {
                            guard scope.isCurrent(in: controller) else { return }; prepareNode?(node.id)
                        } : nil, permitsPreparation: !readOnly && controller.canEditCanvas, nodeID: node.id)

                    if definition == nil {
                        Label(workflowText(languageStore, "workflow.node.unknownOperation"), systemImage: "questionmark.diamond")
                            .modifier(WorkflowNodeNotice(scale: scale, palette: palette)).allowsHitTesting(false)
                    }
                }.padding(.horizontal, 12 * scale).padding(.bottom, 8 * scale)
            }
        }
        .font(.system(size: WorkbenchDesign.Icon.small * scale))
        .padding(.vertical, WorkbenchDesign.Space.block * scale)
        .frame(width: cardWidth * scale, alignment: .leading)
        .accessibilityElement(children: .contain)
        // SwiftUI reports the union of these controls, including their overhanging port hits.
        .accessibilityIdentifier("workflow-node-controls-" + node.id.uuidString)
        // Reserve the entire edge-port hit region inside the hosting bounds.
        // Only the plate paints; this transparent margin is not another panel.
        .padding(.horizontal, 11 * scale)
        .background {
            let shape = WorkflowConnectionGeometry.plateShape(scale: scale)
            WorkflowNodePlateReceiver(nodeID: node.id, scale: scale)
                .modifier(WorkflowHandPointerStyle(presentation: pointerPresentation, tool: tool))
                .frame(width: cardWidth * scale)
                .workbenchPanel(in: shape)
                .modifier(WorkflowNodePressFeedback(nodeID: node.id, presentation: pointerPresentation,
                    shape: shape, ink: palette.foregroundColor))
        }
        .overlay {
            if selected {
                WorkflowConnectionGeometry.plateShape(scale: scale)
                    .strokeBorder(palette.accentColor, lineWidth: WorkbenchDesign.Stroke.selection * scale)
                    .frame(width: cardWidth * scale).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if let resizePreview {
                RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.panel * scale).fill(palette.ink(WorkbenchDesign.Ink.track))
                    .frame(width: resizePreview.width * scale, height: resizePreview.height * scale)
                    .padding(.leading, 11 * scale).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isContainer && !collapsed && !readOnly {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 10 * scale))
                    .frame(width: 20 * scale, height: 20 * scale).contentShape(Rectangle()).padding(.trailing, 12 * scale)
                    .workflowNodeControl(node.id).accessibilityLabel(workflowText(languageStore, "container.resize"))
                    .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                        if resizeTarget == nil { resizeTarget = controller.canvasInsertionTarget() }
                        resizePreview = CGSize(width: min(1200, max(300, WorkflowCanvasLayoutPolicy.width(node.id, in: graph) + value.translation.width / scale)),
                            height: min(1000, max(280, WorkflowCanvasLayoutPolicy.containerHeight(node.id, in: graph) + value.translation.height / scale)))
                    }.onEnded { _ in
                        if let resizeTarget, let resizePreview { controller.resizeContainer(id: node.id, width: resizePreview.width, height: resizePreview.height, target: resizeTarget) }
                        resizePreview = nil; resizeTarget = nil
                    })
            }
        }
        .background {
            Color.clear.frame(width: cardWidth * scale)
                .anchorPreference(key: WorkflowNodeToolbarAnchor.self, value: .bounds) { bounds in
                    soleSelection ? .init(bounds: bounds, content: AnyView(toolbar(menu, menu: menu))) : nil
                }
        }
        .preference(key: WorkflowFilterInspectorProjectionKey.self, value:
            soleSelection && isContainer
                ? WorkflowFilterInspectorProjection(nodeID: node.id, graphID: graph.id, projectID: scope.projectID,
                    instanceID: scope.instanceID, presentation: containerPresentation) : nil)
        // The padded drop surface still covers the port margins.
        .contentShape(WorkflowConnectionGeometry.plateShape(scale: scale))
        .dropDestination(for: WorkflowCanvasTransfer.self) { (items: [WorkflowCanvasTransfer], _: CGPoint) -> Bool in
            acceptAsset(items)
        }
        .workbenchContextMenu(shape: WorkflowConnectionGeometry.plateShape(scale: scale),
                              horizontalInset: 11 * scale, beforeOpen: selectForMenu) {
            if controller.selectedNodeIDs.count > 1, controller.selectedNodeIDs.contains(node.id), let selectionMenu {
                selectionMenu()
            } else { menu }
        }
        .environment(\.workbenchMenuContext, "node:\(scope.projectID):\(scope.instanceID):\(scope.rootGraphID):\(scope.rootRevision):\(scope.bodyPath):\(scope.graphID):\(node.id)")
        .workbenchSurface(.node, group: "node:\(node.id)")
        .accessibilityActions {
            ForEach(menu.accessibleLeaves, id: \.id) { item in
                Button(item.title) { if item.enabled && item.isCurrent() { item.action?() } }.disabled(!item.enabled)
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("workflow-node-\(node.id.uuidString)")
    }

    private func toolbar(_ actions: WorkbenchMenuRows, menu: WorkbenchMenuRows) -> some View {
        HStack(spacing: WorkbenchDesign.Space.segmentGap) {
            commandButton("node.through", symbol: "play.fill", size: WorkbenchDesign.Icon.compactAction, in: actions)
            commandButton("node.only", symbol: "arrow.clockwise", size: WorkbenchDesign.Icon.tool, in: actions)
            commandButton("node.copy", symbol: "plus.square.on.square", size: WorkbenchDesign.Icon.tool, in: actions)
            commandButton("node.delete", symbol: "trash", size: WorkbenchDesign.Icon.tool, in: actions)
            WorkbenchMenu { menu } label: {
                Image(systemName: "ellipsis").font(.system(size: WorkbenchDesign.Icon.tool)).frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control)
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).help(workflowText(languageStore, "container.more"))
            .accessibilityLabel(workflowText(languageStore, "container.more"))
            .accessibilityIdentifier("workflow-node-menu-" + node.id.uuidString)
        }
        .padding(WorkbenchDesign.Space.compactInset).fixedSize().workbenchPanel(in: Capsule())
        .environment(\.workbenchMenuContext, "node:\(scope.projectID):\(scope.instanceID):\(scope.rootGraphID):\(scope.rootRevision):\(scope.bodyPath):\(scope.graphID):\(node.id)")
        .accessibilityElement(children: .contain).accessibilityIdentifier("workflow-node-actions-" + node.id.uuidString)
    }

    @ViewBuilder private func commandButton(_ id: String, symbol: String, size: CGFloat, in actions: WorkbenchMenuRows) -> some View {
        if let command = actions.accessibleLeaves.first(where: { $0.id == id }) {
            Button {
                if command.enabled && command.isCurrent() { command.action?() }
            } label: {
                Image(systemName: symbol).font(.system(size: size)).frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control)
            }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).disabled(!command.enabled)
            .opacity(command.enabled ? 1 : WorkbenchDesign.Ink.disabled)
            .accessibilityLabel(command.title)
            .help(!command.enabled ? canvasHelpReason(controller, readOnly: readOnly, language: languageStore) ?? command.help ?? command.title : command.title)
        }
    }

    private var modelDescriptor: ModelNodeDescriptor? {
        guard let definition, definition.modelKind != nil else { return nil }
        let choice = controller.modelChoices.first { $0.id == modelIdentity && $0.kind == definition.modelKind }
            ?? WorkflowModelRoutes.draftChoice(operationID: node.operationID, modelID: modelIdentity)
        return choice.flatMap(ModelDescriptors.descriptor(for:))
    }

    private var containerCollapsedSummary: String {
        let step = controller.latestStep(for: node.id)
        let value = step?.inputs["input"] ?? step?.outputs["output"]
        let count: Int
        switch value {
        case .collection(let items): count = items.count
        case .data(.list(_, let items)): count = items.count
        case .some: count = 1
        case .none: count = node.librarySources?.count ?? (node.assetReference == nil ? node.dataConfiguration?.items.count ?? 0 : 1)
        }
        let mode = workflowText(languageStore, node.operationID == WorkflowAssetContainer.filterID ? "container.manual" : "container.preview")
        let selected = step?.decision?.selectedItemIDs?.count ?? step?.containerSelectionDraft?.count ?? 0
        return mode + " · \(count) · " + workflowText(languageStore, "container.selected") + " \(selected)"
    }
    private var identitySummary: String {
        return WorkflowNodeIdentity.resolve(node: node, definition: definition,
            modelChoices: controller.modelChoices, assets: controller.availableAssets,
            tools: controller.tools, language: languageStore).detail ?? ""
    }

    private func portGrid(_ definition: WorkflowOperationDefinition) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<max(definition.inputs.count, definition.outputs.count), id: \.self) { index in
                HStack(spacing: 12 * scale) {
                    portCell(index < definition.inputs.count ? definition.inputs[index] : nil, input: true)
                    portCell(index < definition.outputs.count ? definition.outputs[index] : nil, input: false)
                }.frame(height: WorkflowNodePortLayout.rowHeight(collapsed: collapsed) * scale)
            }
        }
    }

    private func portCell(_ port: WorkflowPortDefinition?, input: Bool) -> some View {
        ZStack(alignment: input ? .leading : .trailing) {
            Color.clear
            if let port {
                if !collapsed {
                    Text(WorkflowCanvasPresentation.portTitle(operationID: node.operationID,
                        port: port, input: input, language: languageStore))
                        .font(nodeFont(WorkbenchDesign.Font.caption)).lineLimit(1)
                        .foregroundStyle(!input || port.required ? palette.foregroundColor : palette.secondaryColor)
                        .frame(maxWidth: .infinity, alignment: input ? .leading : .trailing)
                        .padding(input ? .leading : .trailing, WorkbenchDesign.Workflow.portLabelInset * scale)
                        .help(WorkflowCanvasPresentation.portDetail(port, language: languageStore))
                        .allowsHitTesting(false)
                }
                portButton(port, input: input).offset(x: (input ? -11 : 11) * scale)
            }
        }.frame(maxWidth: .infinity)
    }

    private func portButton(_ port: WorkflowPortDefinition, input: Bool) -> some View {
        let identity = WorkflowPortIdentity(nodeID: node.id, port: port.id, input: input)
        return Button { onSelectPort(identity) } label: {
            Circle().fill(input && !port.required ? palette.canvasColor.opacity(WorkbenchDesign.Ink.portOutline) : WorkflowPortStyle.color(for: port))
                .overlay {
                    if input && !port.required { Circle().strokeBorder(WorkflowPortStyle.color(for: port), lineWidth: WorkbenchDesign.Stroke.selection * scale) }
                }
                .background { Circle().strokeBorder(palette.canvasColor.opacity(WorkbenchDesign.Ink.portOutline), lineWidth: WorkbenchDesign.Stroke.selection * scale).padding(-WorkbenchDesign.Space.segmentGap * scale) }
                .frame(width: WorkbenchDesign.Workflow.portDiameter * scale, height: WorkbenchDesign.Workflow.portDiameter * scale)
                .anchorPreference(key: WorkflowPortAnchorPreferenceKey.self, value: .center) { [identity: $0] }
                .frame(width: 22 * scale, height: WorkflowNodePortLayout.hitHeight(collapsed: collapsed) * scale).contentShape(Ellipse())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workflow-node-port-" + node.id.uuidString + (input ? "-input-" : "-output-") + port.id)
        .disabled(readOnly || tool == .hand || !controller.canEditCanvas)
        .help(WorkflowCanvasPresentation.portTitle(operationID: node.operationID,
            port: port, input: input, language: languageStore) + " — "
            + WorkflowCanvasPresentation.portDetail(port, language: languageStore))
        .accessibilityLabel(workflowText(languageStore, "workflow.port.accessibility", arguments: [
                "direction": input ? workflowText(languageStore, "workflow.port.input")
                    : workflowText(languageStore, "workflow.port.output"),
                "title": WorkflowCanvasPresentation.portTitle(operationID: node.operationID,
                    port: port, input: input, language: languageStore),
                "detail": WorkflowCanvasPresentation.portSummary(port, language: languageStore)]))
        .overlay {
            WorkflowPortDragReceiver(port: identity, scope: scope,
                enabled: !readOnly && tool == .pointer && controller.canEditCanvas,
                visibleAt: { portVisible(identity, $0) },
                onClick: { onSelectPort(identity) },
                onChange: { onPortDrag(identity, $0) }, onEnd: onPortDragEnd)
        }
    }

    private func acceptAsset(_ items: [WorkflowCanvasTransfer]) -> Bool {
        if items.count == 1, items[0].libraryPayload != nil {
            controller.reportIssue(DIssue("Drop target changed", code: "container.dropTarget"))
            return true
        }
        guard items.count == 1, !readOnly, controller.canEditCanvas,
              controller.readOnlyReason == nil,
              definition?.interaction == .assetInput,
              scope.isCurrent(in: controller),
              let item = try? items[0].validated(),
              let identity = WorkflowCanvasAssetIdentity.payload(item) else { return false }
        return onBindAsset(identity.project, identity.instance, identity.asset, node.id)
    }
}

struct WorkflowGraphGeometry {
    let graph: WorkflowGraph
    let translation: CGSize
    let size: CGSize
    private let previewPositions: [UUID: CGPoint]
    private let rawMaximum: CGPoint
    let estimatedHeights: [UUID: CGFloat]

    init(
        graph: WorkflowGraph,
        tools: [WorkflowToolDefinition] = [],
        registry: WorkflowRegistry = .standard,
        previewPositions: [UUID: CGPoint] = [:],
        translation requestedTranslation: CGSize? = nil,
        minimumSize: CGSize = .zero
    ) {
        self.graph = graph
        self.previewPositions = previewPositions
        let raw = graph.nodes.enumerated().map { index, node in
            previewPositions[node.id] ?? Self.rawPosition(node.id, index: index, graph: graph)
        }
        let minimumX = zip(raw, graph.nodes).map { $0.x - WorkflowCanvasLayoutPolicy.width($1.id, in: graph) / 2 }.min() ?? 0
        let heights = graph.nodes.map { node -> CGFloat in
            let definition = registry.definition(for: node, tools: tools)
            if graph.layout.first(where: { $0.nodeID == node.id })?.collapsed == true {
                return WorkflowNodePortLayout.portBottom(inputs: definition?.inputs.count ?? 0, outputs: definition?.outputs.count ?? 0, collapsed: true)
                    + (WorkflowAssetContainer.isContainer(node.operationID) ? 28 : 0)
            }
            if WorkflowAssetContainer.isContainer(node.operationID) { return WorkflowCanvasLayoutPolicy.containerHeight(node.id, in: graph) }
            return CGFloat(WorkflowLayout.cardHeightBudget(inputs: definition?.inputs.count ?? 1,
                outputs: definition?.outputs.count ?? 1))
        }
        estimatedHeights = Dictionary(uniqueKeysWithValues: zip(graph.nodes.map(\.id), heights))
        let minimumY = raw.map { $0.y - WorkflowNodePortLayout.titleHeight / 2 }.min() ?? 0
        let naturalTranslation = CGSize(width: max(0, 30 - minimumX), height: max(0, 24 - minimumY))
        translation = requestedTranslation ?? naturalTranslation
        let maximumX = zip(raw, graph.nodes).map { $0.x + WorkflowCanvasLayoutPolicy.width($1.id, in: graph) / 2 - 120 }.max() ?? 0
        let maximumY = zip(raw, heights).map { $0.0.y - WorkflowNodePortLayout.titleHeight / 2 + $0.1 }.max() ?? 0
        rawMaximum = CGPoint(x: maximumX, y: maximumY)
        size = CGSize(width: max(minimumSize.width, max(1_400, maximumX + translation.width + 320)),
                      height: max(minimumSize.height, max(900, maximumY + translation.height + 24)))
    }

    /// Reuse this immutable graph projection when only the retained camera
    /// envelope changes. Keep raw extrema: the minimum canvas size is not an extent.
    func reframed(translation: CGSize, minimumSize: CGSize = .zero) -> Self {
        Self(reframing: self, translation: translation, minimumSize: minimumSize)
    }

    private init(reframing source: Self, translation: CGSize, minimumSize: CGSize) {
        graph = source.graph; previewPositions = source.previewPositions
        estimatedHeights = source.estimatedHeights
        rawMaximum = source.rawMaximum; self.translation = translation
        size = CGSize(width: max(minimumSize.width, max(1_400, rawMaximum.x + translation.width + 320)),
                      height: max(minimumSize.height, max(900, rawMaximum.y + translation.height + 24)))
    }

    func rawPosition(_ nodeID: UUID) -> CGPoint {
        if let preview = previewPositions[nodeID] { return preview }
        let index = graph.nodes.firstIndex { $0.id == nodeID } ?? 0
        return Self.rawPosition(nodeID, index: index, graph: graph)
    }

    func displayPosition(_ nodeID: UUID) -> CGPoint {
        let point = rawPosition(nodeID)
        return CGPoint(x: point.x + translation.width, y: point.y + translation.height)
    }

    func rawPoint(forDisplayPoint point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - translation.width, y: point.y - translation.height)
    }

    private static func rawPosition(_ nodeID: UUID, index: Int, graph: WorkflowGraph) -> CGPoint {
        if let layout = graph.layout.first(where: { $0.nodeID == nodeID }) {
            return CGPoint(x: CGFloat(layout.x), y: CGFloat(layout.y))
        }
        return WorkflowCanvasLayoutPolicy.fallbackPosition(index: index)
    }
}

struct WorkflowCanvasScrollObservation: Equatable {
    let contentOffset: CGPoint
    let containerSize: CGSize
    let zoom: CGFloat
    var isGestureEnd = false
    let visibleRawCenter: CGPoint
    var contentSize: CGSize? = nil

    /// A saved logical center can become unreachable after graph or window
    /// geometry changes. Accept the actual clamped endpoint, not an endless
    /// wait for coordinates outside the native scroll surface.
    func hasReachedRestoredCenter(_ target: CGPoint) -> Bool {
        guard zoom.isFinite, zoom > 0, let contentSize,
              containerSize.width > 0, containerSize.height > 0 else { return false }
        let wanted = CGPoint(x: contentOffset.x + (target.x - visibleRawCenter.x) * zoom,
                             y: contentOffset.y + (target.y - visibleRawCenter.y) * zoom)
        let clamped = CGPoint(x: max(0, min(max(0, contentSize.width - containerSize.width), wanted.x)),
                              y: max(0, min(max(0, contentSize.height - containerSize.height), wanted.y)))
        return abs(contentOffset.x - clamped.x) < 1 && abs(contentOffset.y - clamped.y) < 1
    }
}

struct WorkflowCanvasScope: Equatable {
    let rootGraphID: UUID
    let rootRevision: UUID
    let graphID: UUID
    let bodyPath: [WorkflowBodyLocation]
    var projectID: UUID? = nil
    var instanceID: UUID? = nil

    var identity: WorkflowCanvasScopeIdentity {
        WorkflowCanvasScopeIdentity(rootGraphID: rootGraphID, graphID: graphID, bodyPath: bodyPath,
                                    projectID: projectID, instanceID: instanceID)
    }

    @MainActor
    func isCurrent(in controller: WorkflowController) -> Bool {
        guard projectID == controller.projectID, instanceID == controller.projectInstanceID,
              let currentRoot = controller.rootGraph,
              let currentGraph = controller.graph else { return false }
        return matches(
            rootGraphID: currentRoot.id,
            rootRevision: currentRoot.revision,
            graphID: currentGraph.id,
            bodyPath: controller.bodyPath
        )
    }

    func matches(
        rootGraphID: UUID,
        rootRevision: UUID,
        graphID: UUID,
        bodyPath: [WorkflowBodyLocation]
    ) -> Bool {
        self.rootGraphID == rootGraphID
            && self.rootRevision == rootRevision
            && self.graphID == graphID
            && self.bodyPath == bodyPath
    }
}

struct WorkflowCanvasScopeIdentity: Equatable {
    let rootGraphID: UUID
    let graphID: UUID
    let bodyPath: [WorkflowBodyLocation]
    var projectID: UUID? = nil
    var instanceID: UUID? = nil
}

/// Retain reachable raw space while this canvas is mounted. Shrinking a graph
/// must not clamp the native camera; a rebase also moves the old far boundary.
struct WorkflowCanvasRetainedExtent: Equatable {
    let identity: WorkflowCanvasScopeIdentity
    let translation: CGSize
    let size: CGSize
    func size(for identity: WorkflowCanvasScopeIdentity, translation next: CGSize) -> CGSize {
        guard identity == self.identity else { return .zero }
        return CGSize(width: max(0, size.width + next.width - translation.width),
                      height: max(0, size.height + next.height - translation.height))
    }
}

struct WorkflowCanvasStableOrigin: Equatable {
    let identity: WorkflowCanvasScopeIdentity
    let translation: CGSize
}

enum WorkflowCanvasOriginPolicy {
    static func resolved(
        natural: CGSize,
        retained: CGSize?,
        active: CGSize?
    ) -> CGSize {
        if let active { return active }
        guard let retained else { return natural }
        return CGSize(
            width: max(natural.width, retained.width),
            height: max(natural.height, retained.height)
        )
    }
}

struct WorkflowCanvasNodeDragState: Equatable {
    let sessionID: UUID
    let scope: WorkflowCanvasScope
    let nodeID: UUID
    let originalPosition: CGPoint
    let origin: CGSize
    let originalPositions: [UUID: CGPoint]
    let originalLayouts: [UUID: WorkflowLayout]
    let target: WorkflowCanvasInsertionTarget?
    private(set) var previewPosition: CGPoint

    var previewPositions: [UUID: CGPoint] {
        let dx = previewPosition.x - originalPosition.x
        let dy = previewPosition.y - originalPosition.y
        return originalPositions.mapValues { CGPoint(x: $0.x + dx, y: $0.y + dy) }
    }

    init(
        sessionID: UUID,
        scope: WorkflowCanvasScope,
        nodeID: UUID,
        originalPosition: CGPoint,
        origin: CGSize,
        originalPositions: [UUID: CGPoint] = [:],
        originalLayouts: [UUID: WorkflowLayout] = [:],
        target: WorkflowCanvasInsertionTarget? = nil
    ) {
        self.sessionID = sessionID
        self.scope = scope
        self.nodeID = nodeID
        self.originalPosition = originalPosition
        self.origin = origin
        self.originalPositions = originalPositions.isEmpty ? [nodeID: originalPosition] : originalPositions
        self.originalLayouts = originalLayouts
        self.target = target
        previewPosition = originalPosition
    }

    mutating func update(screenTranslation: CGSize, zoom: CGFloat) {
        previewPosition = WorkflowCanvasDragGeometry.rawPosition(
            original: originalPosition,
            screenTranslation: screenTranslation,
            zoom: zoom
        )
    }

    func canCommit(
        currentScope: WorkflowCanvasScope?,
        graph: WorkflowGraph?,
        currentPosition: CGPoint?,
        readOnly: Bool,
        isRunning: Bool
    ) -> Bool {
        guard !readOnly, !isRunning,
              currentScope == scope,
              graph?.id == scope.graphID,
              graph?.nodes.contains(where: { $0.id == nodeID }) == true,
              currentPosition == originalPosition,
              previewPosition.x.isFinite, previewPosition.y.isFinite else { return false }
        return true
    }
}

enum WorkflowCanvasGestureSessionEvent: Equatable {
    case began(UUID)
    case changed(UUID)
}

struct WorkflowCanvasGestureSessionState: Equatable {
    private(set) var sessionID: UUID?

    mutating func change() -> WorkflowCanvasGestureSessionEvent {
        if let sessionID { return .changed(sessionID) }
        let sessionID = UUID()
        self.sessionID = sessionID
        return .began(sessionID)
    }

    mutating func end() -> UUID? {
        defer { sessionID = nil }
        return sessionID
    }

    mutating func cancel() -> UUID? {
        defer { sessionID = nil }
        return sessionID
    }
}

/// Session snapshots are not view dependencies. Only the moving wrappers and the
/// wire drawing consume offset; the surface observes the start/end node set.
@MainActor @Observable
final class WorkflowCanvasNodeDragPresentation {
    @ObservationIgnored private var coordinator = WorkflowCanvasNodeDragCoordinator()
    @ObservationIgnored private var gestureZoom: CGFloat = 1
    @ObservationIgnored var latestPortCenters: [WorkflowPortIdentity: CGPoint] = [:]
    @ObservationIgnored var latestControlBounds: [CGRect] = []
    @ObservationIgnored var latestOwnedControlBounds: [UUID: [CGRect]] = [:]
    private(set) var movingNodeIDs: Set<UUID> = []
    private(set) var offset = CGSize.zero
    var active: WorkflowCanvasNodeDragState? { coordinator.active }

    @discardableResult
    func begin(_ state: WorkflowCanvasNodeDragState, screenTranslation: CGSize, zoom: CGFloat) -> Bool {
        guard coordinator.begin(state, screenTranslation: screenTranslation, zoom: zoom) else { return false }
        gestureZoom = zoom
        movingNodeIDs = Set(state.originalPositions.keys)
        publishOffset()
        return true
    }

    @discardableResult
    func update(sessionID: UUID, nodeID: UUID, scope: WorkflowCanvasScope,
                screenTranslation: CGSize, zoom: CGFloat) -> Bool {
        guard coordinator.update(sessionID: sessionID, nodeID: nodeID, scope: scope,
            screenTranslation: screenTranslation, zoom: gestureZoom) else { return false }
        publishOffset()
        return true
    }

    func finish(sessionID: UUID, nodeID: UUID, scope: WorkflowCanvasScope,
                screenTranslation: CGSize, zoom: CGFloat) -> WorkflowCanvasNodeDragState? {
        guard let result = coordinator.finish(sessionID: sessionID, nodeID: nodeID, scope: scope,
            screenTranslation: screenTranslation, zoom: gestureZoom) else { return nil }
        clearPresentation()
        return result
    }

    func cancel(sessionID: UUID) {
        coordinator.cancel(sessionID: sessionID)
        if active == nil { clearPresentation() }
    }

    func invalidate() {
        coordinator.invalidate()
        clearPresentation()
    }

    private func publishOffset() {
        guard let active else { return }
        let next = CGSize(width: active.previewPosition.x - active.originalPosition.x,
                          height: active.previewPosition.y - active.originalPosition.y)
        if offset != next { offset = next }
    }

    private func clearPresentation() {
        movingNodeIDs = []
        offset = .zero
    }
}

// Observe cursor feedback at the leaf, not while constructing graph/card content.
private struct WorkflowNodePressFeedback: ViewModifier {
    let nodeID: UUID
    let presentation: WorkflowCanvasPointerPresentation
    let shape: WorkbenchControlShape
    let ink: Color

    func body(content: Content) -> some View {
        content.modifier(WorkbenchButtonFeedback(shape: shape, isPressed: presentation.pressedNode == nodeID,
            ink: ink, focusOverride: false))
    }
}

struct WorkflowHandPointerStyle: ViewModifier {
    let presentation: WorkflowCanvasPointerPresentation
    let tool: WorkflowCanvasTool

    func body(content: Content) -> some View {
        let pressed = tool == .hand && presentation.pressed
        #if DEBUG
        let _ = WorkflowCanvasUpdateProbe.handPointerStyle?(tool, pressed)
        #endif
        content.pointerStyle(tool == .hand ? (pressed ? .grabActive : .grabIdle) : nil)
    }
}
