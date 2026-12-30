import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

extension WorkflowCanvasView {
    func panels(height: CGFloat, width: CGFloat) -> some View {
        let shown = (inspector: showInspector, library: showLibrary)
        let shell = WorkbenchShellLayout(viewport: .init(width: width, height: height), navigationTop: navigationTop,
            modeWidth: navigationModeWidth, requested: sidebars.requestedWidths(at: width), leading: showInspector, trailing: showLibrary)
        let panelWidths = shell.widths
        let targetCanvasWidth = max(1, width - 2 * Self.canvasInset) // Sidebars cover this fixed workspace; they never reserve canvas space.
        let inspectedNodeID = shown.inspector && panelsState.preparation == .configuration
            && selectedNodes.count == 1 ? selectedNodes.first?.id : nil
        return ZStack(alignment: .bottom) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                WorkflowCanvasCameraScope(camera: camera, controller: controller,
                    context: viewContext, changed: userChangedZoom) { zoom in
                let measuredContext = viewContext
                WorkflowGraphSurface(controller: controller, graph: controller.graph,
                    visibleOperationRect: shell.center.offsetBy(dx: -(width - targetCanvasWidth) / 2, dy: 0),
                    scrollLimitY: min(height - dockStackHeight, cornerToolsTop ?? height),
                    zoom: zoom,
                    tool: $canvasTool,
                    navigationRequest: $navigationRequest,
                    viewportInteractionLocked: $viewportInteractionLocked,
                    viewContext: viewContext,
                    pendingConnection: $pendingConnection, selectedConnectionID: $selectedConnectionID,
                    readOnly: !controller.canEditCanvas,
                    inspectedNodeID: inspectedNodeID, runTargetNodeID: validRunTarget?.id,
                    planMarks: currentPlanMarks,
                    onPlan: presentPlan, onSetRunTarget: setRunTarget,
                    onPlanRange: planNodeRange, onViewResults: viewNodeResults, nodeSizeObserver: { id, size in
                        guard camera.owner == ObjectIdentifier(controller),
                              camera.context == measuredContext, viewContext == measuredContext else { return }
                        measuredCardSizes[id] = size
                        fitNewGraphIfMeasured()
                        nodeSizeObserver?(id, size)
                    },
                    viewportSizeObserver: { measurement in
                        guard viewContext == measuredContext else { return }
                        camera.recordViewport(measurement)
                        fitNewGraphIfMeasured()
                    },
                    portCenterObserver: portCenterObserver,
                    onScrollObservation: { context, observation in
                        guard camera.owner == ObjectIdentifier(controller),
                              camera.restoredOwner == ObjectIdentifier(controller) else { return }
                        if observation.isGestureEnd {
                            // An interrupted pan may finish after another graph has mounted.
                            // Save its captured context without moving the new graph's insertion point.
                            viewStates.capture(zoom: observation.zoom, rawVisibleCenter: observation.visibleRawCenter,
                                selectedNodeID: viewStates.state(for: context)?.selectedNodeID, for: context, makeCurrent: false)
                        }
                        guard context == viewContext, camera.context == context else { return }
                        if observation.isGestureEnd { camera.restoringCenter = nil }
                        if let target = camera.restoringCenter {
                            guard abs(observation.zoom - camera.zoom) < 0.0001,
                                  observation.hasReachedRestoredCenter(target) else { return }
                            camera.restoringCenter = nil
                        }
                        camera.visibleCenter = observation.visibleRawCenter
                        camera.insertionPoint = observation.visibleRawCenter
                        rememberViewContext()
                        scrollObserver?(context, observation)
                    },
                    onNavigationTakeover: {
                        guard camera.owner == ObjectIdentifier(controller),
                              camera.context == measuredContext, viewContext == measuredContext else { return }
                        camera.pendingFirstFit = nil; camera.restoringCenter = nil; navigationRequest = nil
                    },
                    onDropItem: dropItem,
                    onDropCanvasFile: onDropCanvasFile,
                    onBindAsset: { project, instance, asset, node in
                        guard controller.canEditCanvas,
                              WorkflowCanvasAssetIdentity.acceptsOwnProject(
                                  projectID: project, instanceID: instance, assetID: asset,
                                  currentProjectID: controller.projectID,
                                  currentInstanceID: controller.projectInstanceID,
                                  acceptsLegacyAsset: acceptsLegacyAsset),
                              controller.availableAssets.contains(where: { $0.id == asset }),
                              let target = controller.assetBindingTarget(nodeID: node) else { return false }
                        Task { await controller.bindLibraryAsset(projectID: project, assetID: asset, target: target) }
                        return true
                    }, onInspect: inspectNode, onChooseModel: chooseMissingModel,
                    editText: { id in inspectNode(id); pendingTextFocus = id },
                    starters: { AnyView(WorkflowStarters(commands: canvasCommands)) }, onClearSelection: { panelsState.clearSelection() },
                    onRequestKeyboardFocus: {
                        if contentVisible { workspaceKeyboardFocused = true }
                    }, onQuickUse: onQuickUse, onViewInternals: { nodeToolDetails = .init(reference: $0) },
                    blankMenu: { canvasContextRows }, selectionMenu: { selectedContextRows })
                    .onPreferenceChange(WorkflowFilterInspectorProjectionKey.self) { filterInspector = $0 }

                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                }.frame(width: targetCanvasWidth)
                    .workbenchMeasureLayout("workflow-center")
                .transaction { $0.animation = nil }
                    .frame(maxWidth: .infinity).clipped()
                WorkbenchSidebar(leading: true, expanded: shown.inspector,
                    title: workspaceText(languageStore, "operations"), identifier: "canvas-inspector-toggle",
                    hostIdentifier: "canvas-inspector-host", toggle: {
                        showInspector.toggle(); narrowLibrary = false
                    }, header: { AnyView(preparationTabs) }) { preparationPanel }
                    .frame(width: shown.inspector ? panelWidths.leading : WorkbenchDesign.Shell.dropletSize, alignment: .leading)
                    .onDrop(of: WorkflowPanelDropRefusal.types, delegate: WorkflowPanelDropRefusal())
                    // The sidebar clips its own content; this layout slot must
                    // neither crop the glass shadow nor animate across the button.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, shell.panelTop).padding(.bottom, WorkbenchDesign.Space.block)
                WorkbenchSidebar(leading: false, expanded: shown.library,
                    title: layoutText(languageStore, "assetLibrary"), identifier: "canvas-library-toggle",
                    hostIdentifier: "canvas-library-host", toggle: {
                        showLibrary.toggle(); narrowLibrary = true
                    }, actions: { AnyView(resourceActions) }) { resourcePanel }
                    .frame(width: shown.library ? panelWidths.trailing : WorkbenchDesign.Shell.dropletSize, alignment: .trailing)
                    .onDrop(of: WorkflowPanelDropRefusal.types, delegate: WorkflowPanelDropRefusal())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, shell.panelTop).padding(.bottom, WorkbenchDesign.Space.block)
            }
            .padding(.horizontal, WorkbenchDesign.Space.block)
            VStack(spacing: 0) {
                if let note = quickNotice, note.owner == ObjectIdentifier(controller),
                   let graph = controller.graph, graph.id == note.graph, !controller.isRunning,
                   note.failure == nil || controller.hasSaveFailure,
                   note.node.map({ id in graph.nodes.contains { $0.id == id } }) ?? true {
                    continuationStrip(note, name: graph.name)
                        .frame(maxWidth: max(1, shell.center.width - 24)).padding(.bottom, 8)
                }
                secondaryRunSurface(width: shell.center.width, height: shell.center.height)
                    .padding(.bottom, workspaceDraft != nil || runSettingsVisible || activityVisible ? 8 : 0)
                runDock
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { runDockWidth = $0 }
                    .frame(maxWidth: max(1, shell.center.width - WorkbenchDesign.Workflow.toolbarSideReserve))
            }.padding(.bottom, 16).offset(x: shell.center.midX - width / 2)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockStackHeight = $0 }
                .modifier(WorkbenchSidebarMotion(expanded: shown.inspector))
                .modifier(WorkbenchSidebarMotion(expanded: shown.library))
            WorkflowCornerToolsPlacement(top: $cornerToolsTop) { toolsWidth in
                WorkbenchFloatingLayout.canvasTools(center: shell.center, dockWidth: runDockWidth,
                    toolsWidth: toolsWidth,
                    runPanelHeight: workspaceDraft != nil || runSettingsVisible || activityVisible ? WorkbenchFloatingLayout.runPanelHeight(available: shell.center.height) : 0,
                    panelWidth: WorkflowDockLayout.panelWidth(available: shell.center.width, settings: workspaceDraft == nil && runSettingsVisible))
            } content: { cornerTools(targetWidth: targetCanvasWidth) }
                .modifier(WorkbenchSidebarMotion(expanded: shown.inspector))
                .modifier(WorkbenchSidebarMotion(expanded: shown.library))
        }
        .onChange(of: quickNotice?.retires(planOpen: workspaceDraft != nil, running: controller.isRunning) == true, initial: true) { _, retires in
            if retires { quickNotice?.close() }
        }
        .overlay(alignment: .top) {
            captureControls
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { captureWidth = $0 }
                .frame(maxWidth: shell.center.width).padding(.top, shell.panelTop + WorkbenchDesign.Space.gap)
                .offset(x: shell.center.midX - width / 2)
                .modifier(WorkbenchSidebarMotion(expanded: shown.inspector))
                .modifier(WorkbenchSidebarMotion(expanded: shown.library))
        }
        .overlay(alignment: .topLeading) {
            if !controller.bodyPath.isEmpty {
                let left = shell.center.minX + WorkbenchDesign.Space.gap
                let right = captureWidth > 0 ? shell.center.midX - captureWidth / 2 - WorkbenchDesign.Space.gap : shell.center.maxX - WorkbenchDesign.Space.gap
                bodyLocation
                    .frame(maxWidth: max(0, right - left), alignment: .leading)
                    .padding(.leading, left).padding(.top, shell.center.minY + WorkbenchDesign.Space.gap)
                    .modifier(WorkbenchSidebarMotion(expanded: shown.inspector))
                    .modifier(WorkbenchSidebarMotion(expanded: shown.library))
            }
        }
        .environment(\.workbenchMaximumSidebarWidth, WorkbenchShellLayout.maximumWidth(at: width))
            .environment(\.workbenchPanelWidths, panelWidths)
        .environment(\.workbenchSidebars, sidebars)
    }

    /// Clamp the breadcrumb to its intrinsic text width, the adjacent recorder, and the 360 pt design limit.
    private struct BreadcrumbLimit: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let label = subviews.first else { return .zero }
            let ideal = label.sizeThatFits(.unspecified)
            return CGSize(width: min(ideal.width, WorkbenchDesign.Workflow.breadcrumbMaxWidth, proposal.width ?? WorkbenchDesign.Workflow.breadcrumbMaxWidth), height: ideal.height)
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }

    private var bodyLocation: some View {
        HStack(spacing: WorkbenchDesign.Space.block) {
            Button {
                rememberViewContext()
                controller.closeBody()
            } label: {
                HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                    Image(systemName: "arrow.up.backward").font(.system(size: WorkbenchDesign.Icon.compactAction))
                    Text(text("workflow.language.control.back", "返回上一级"))
                }.padding(.horizontal, WorkbenchDesign.Space.contentInset).frame(height: WorkbenchDesign.Height.control)
                    .background(palette.ink(WorkbenchDesign.Ink.selected), in: WorkbenchControlShape.capsule)
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover)).fixedSize()
            BreadcrumbLimit {
                Text(bodyBreadcrumb).font(.system(size: WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail)
                    .lineLimit(1).help(bodyBreadcrumb)
            }
        }.fixedSize(horizontal: false, vertical: true)
            .padding(.leading, WorkbenchDesign.Space.compactInset).padding(.trailing, WorkbenchDesign.Space.wideLabelInset).frame(height: WorkbenchDesign.Height.bar).workbenchPanel(in: Capsule())
            .accessibilityElement(children: .contain).accessibilityIdentifier("workflow-body-location")
    }

    private func secondaryRunSurface(width: CGFloat, height: CGFloat) -> some View {
        let opened = workspaceDraft != nil || runSettingsVisible || activityVisible
        let panelHeight = WorkbenchFloatingLayout.runPanelHeight(available: height)
        return ZStack(alignment: .bottom) {
            if visitedRecords || activityVisible {
                retained(recordsPanel, visible: activityVisible && workspaceDraft == nil && !runSettingsVisible, id: "workflow-records-retained")
                    .frame(width: WorkflowDockLayout.panelWidth(available: width), height: panelHeight)
                    .background {
                        if activityVisible && workspaceDraft == nil && !runSettingsVisible { Color.clear.workbenchPanel(cornerRadius: 18) }
                    }
            }
            if let draft = workspaceDraft {
                WorkflowWorkspaceRunPlan(controller: controller, draft: draft, close: { workspaceDraft = nil },
                    inputsChanged: { planInputLabels = $0 }, preview: { value, call, title, port in openValue(value, call, title, port: port) },
                    options: $runOptions, settings: { workspaceDraft = nil; runSettingsVisible = true },
                    recheck: { refreshPlan(draft) }, chooseModel: chooseMissingModel,
                    addModel: {
                        guard workspaceDraft?.id == draft.id, draft.isCurrent(in: controller) else { return }
                        onManageModels()
                    }, chooseNested: { item in
                        guard workspaceDraft?.id == draft.id, draft.isCurrent(in: controller),
                              draft.selections.contains(item) else { return }
                        onNestedModel(item)
                    },
                    chooseFolder: destinationEnabled ? guarded(onDestination) : nil)
                    .onChange(of: controller.modelSelections(in: draft.slice.plan)) { _, _ in
                        if controller.rootGraph == draft.graph { refreshPlan(draft) }
                    }
                    .onChange(of: controller.destinationVersion) { _, _ in refreshPlan(draft) }
                    .onChange(of: controller.graph?.nodes.map { $0.parameters["modelID"]?.string }) { _, _ in
                        if controller.graph?.nodes.map({ $0.id }) == draft.graph.nodes.map({ $0.id }) { refreshPlan(draft) }
                    }
                    .frame(width: WorkflowDockLayout.panelWidth(available: width), height: panelHeight)
                    .workbenchPanel(in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.panel, style: .continuous))
                    .workbenchMeasureLayout("workflow-workspace-plan")
            } else if runSettingsVisible {
                runSettings.frame(width: WorkflowDockLayout.panelWidth(available: width, settings: true), height: panelHeight).workbenchPanel(cornerRadius: WorkbenchDesign.Radius.panel)
            }
        }.frame(height: opened ? panelHeight : 0, alignment: .bottom)
            .onChange(of: activityVisible, initial: true) { _, visible in if visible { visitedRecords = true } }
    }

    func text(_ key: String, _ fallback: String) -> String {
        workflowText(languageStore, key)
    }
    var selectedNodes: [WorkflowNode] {
        WorkflowObjectSelection.nodes(in: controller.graph, single: controller.selectedNodeID,
            multiple: controller.selectedNodeIDs, connection: selectedConnectionID)
    }
    @ViewBuilder private var objectInspector: some View {
        if let connection = controller.graph?.connections.first(where: { $0.id == selectedConnectionID }) {
            WorkflowCanvasConnectionInspector(controller: controller, connection: connection,
                onClose: { selectedConnectionID = nil })
        } else if selectedNodes.count > 1 {
            VStack(alignment: .leading, spacing: 14) {
                Text(text("workflow.selection.count", "已选择 {count} 个节点").replacingOccurrences(of: "{count}", with: String(selectedNodes.count)))
                    .font(.headline)
                ForEach(selectedNodes) { node in Text(node.title).lineLimit(2) }
                Button(text("refinement.workflow.extractSelection", "组合为自定义节点…")) { extractSelection = true; toolsPresented = true }
                    .disabled(!controller.canEditCanvas)
                Button(text("workflow.selection.clear", "清除选择")) {
                    controller.selectedNodeID = nil; controller.selectedNodeIDs = []
                }
                Spacer()
            }.padding(14)
        } else if let node = selectedNodes.first {
            WorkflowNodeInspector(controller: controller, metadata: metadata, filterInspector: filterInspector, menu: inspectorMenu(for: node), pendingTextFocus: $pendingTextFocus, node: node,
                    readOnly: isReadOnly, onTextModel: { guard selectForAction(node) else { return }; guarded(onTextModel)() }, onImageModel: { guard selectForAction(node) else { return }; guarded(onImageModel)() },
                    onAdditionalModel: { kind in guard selectForAction(node) else { return }; guarded { onAdditionalModel(kind) }() },
                    onImport: { id in guard !isReadOnly else { return }; onImport(id) },
                    onRecord: { id in guard !isReadOnly else { return }; onRecord(id) },
                    onReturnText: { ref in guard !isReadOnly else { return }; onReturnText(ref) },
                onPlan: presentPlan, onPlanRange: presentWorkspacePlan, onQuickUse: onQuickUse,
                onOpenBody: { nodeID, slot in
                    rememberViewContext()
                    controller.openBody(nodeID: nodeID, slot: slot)
                },
                onOpenTool: { reference in
                    rememberViewContext()
                    controller.openToolCopy(reference, suffix: workflowText(languageStore, "workflow.language.tools.copySuffix"))
                }, revealLibrary: revealLibrary)
        } else {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(controller.graph?.name ?? text("workflow.toolbar.noGraph", "选择流程")).font(.title3.bold())
                    Text(text("workflow.overview.counts", "{nodes} 个节点 · {wires} 条连接")
                        .replacingOccurrences(of: "{nodes}", with: String(controller.graph?.nodes.count ?? 0))
                        .replacingOccurrences(of: "{wires}", with: String(controller.graph?.connections.count ?? 0)))
                        .foregroundStyle(.workbenchDetail)
                    Button(text("workflow.language.interface", "设置流程输入与输出…")) { interfacePresented = true }.workbenchHelp("MENU-FLOW-INTERFACE")
                        .disabled(controller.graph == nil || !controller.canEditCanvas)
                    Text(text("workflow.overview.hint", "选择卡片以配置节点；选择连线以查看来源和数据。运行终点在下方单独指定。"))
                        .font(.callout).foregroundStyle(.workbenchDetail)
                }.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 16)
            }
        }
    }

    private func inspectNode(_ id: UUID) {
        guard controller.graph?.nodes.contains(where: { $0.id == id }) == true else { return }
        controller.selectedNodeIDs = []; controller.selectedNodeID = id; selectedConnectionID = nil
        panelsState.inspect(id); showInspector = true; narrowLibrary = false
    }

    private func chooseMissingModel(_ id: UUID) {
        guard !isReadOnly, controller.canEditCanvas,
              let node = controller.graph?.nodes.first(where: { $0.id == id }),
              let definition = controller.registry.definition(for: node, tools: controller.tools),
              let kind = definition.modelKind,
              controller.modelSelection(for: node)?.blocker != nil,
              let target = controller.modelSelectionTarget(nodeID: id),
              controller.canChooseInstallation(target) else { return }
        inspectNode(id)
        onAdditionalModel(kind)
    }

    private func refreshPlan(_ draft: WorkflowWorkspaceRunDraft) {
        guard workspaceDraft?.id == draft.id, ObjectIdentifier(controller) == draft.owner,
              controller.projectID == draft.project, controller.projectInstanceID == draft.instance,
              controller.rootGraph?.id == draft.graph.id, controller.bodyPath.isEmpty,
              controller.rootGraph?.nodes.contains(where: { $0.id == draft.target }) == true else { return }
        presentWorkspacePlan(draft.target, mode: draft.mode)
    }

    private func viewNodeResults(_ id: UUID) {
        guard let node = controller.graph?.nodes.first(where: { $0.id == id }) else { return }
        revealLibrary(.init(controller: controller, source: .node(id), name: node.title))
    }

    func planNodeRange(_ id: UUID, mode: Int) {
        guard controller.rootGraph != nil, controller.bodyPath.isEmpty, !isReadOnly else { return }
        setRunTarget(id); runRange = mode; presentWorkspacePlan(id, mode: mode)
    }

    private func inspectorMenu(for node: WorkflowNode) -> WorkflowNodeMenu? {
        guard let root = controller.rootGraph, let graph = controller.graph, graph.nodes.contains(node) else { return nil }
        let scope = WorkflowCanvasScope(rootGraphID: root.id, rootRevision: root.revision, graphID: graph.id,
            bodyPath: controller.bodyPath, projectID: controller.projectID, instanceID: controller.projectInstanceID)
        return WorkflowNodeMenu(controller: controller, node: node, scope: scope,
            definition: controller.registry.definition(for: node, tools: controller.tools), readOnly: isReadOnly,
            languageStore: languageStore, onPlan: presentPlan, onSetRunTarget: setRunTarget,
            onPlanRange: planNodeRange, onViewResults: viewNodeResults, onQuickUse: onQuickUse, onInspect: inspectNode,
            onViewInternals: { nodeToolDetails = .init(reference: $0) })
    }

    @WorkbenchMenuBuilder private var canvasContextRows: WorkbenchMenuRows {
        let commands = canvasCommands
        for command in commands.edit.dropFirst(2) {
            WorkbenchMenuAction(command.title, id: "canvas." + command.title, action: command.action).disabled(!command.isEnabled)
        }
        WorkbenchMenuDivider()
        for command in commands.zoom {
            WorkbenchMenuAction(command.title, id: "canvas." + command.title, action: command.action).disabled(!command.isEnabled)
        }
        WorkbenchMenuDivider()
        WorkbenchMenuAction(commands.legend.title, action: commands.legend.action).disabled(!commands.legend.isEnabled)
    }

    @WorkbenchMenuBuilder private var selectedContextRows: WorkbenchMenuRows {
        let commands = canvasCommands
        let selectedIDs = controller.selectedNodeIDs
        if let command = commands.createCustomNode {
            WorkbenchMenuAction(command.title, action: command.action).disabled(!command.isEnabled)
                .validation { controller.selectedNodeIDs == selectedIDs }
        }
        WorkbenchMenuDivider()
        if let clear = commands.edit.last {
            WorkbenchMenuAction(clear.title, action: clear.action).disabled(!clear.isEnabled)
                .validation { controller.selectedNodeIDs == selectedIDs }
        }
    }

    private func selectForAction(_ node: WorkflowNode) -> Bool {
        guard controller.graph?.nodes.contains(node) == true else { return false }
        controller.selectedNodeID = node.id; return true
    }
    func retained<V: View>(_ content: V, visible: Bool, id: String) -> some View {
        // The surrounding panel owns its plate. A nested canvas fill would leave
        // an opaque rectangle whose width changes with the pane's current content.
        RetainedContentHost(content: content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .workbenchTheme(paintsCanvas: false)
            .environment(\.dLanguageStore, languageStore)
            .environment(\.chatDisplayPreferences, displayPreferences), visible: visible, identifier: id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(visible).accessibilityHidden(!visible)
    }
    private var preparationTabs: some View {
        WorkbenchSidebarTabs(title: workspaceText(languageStore, "operations"),
                selection: Binding(get: { panelsState.preparation }, set: { panelsState.selectPreparation($0) }), choices: [
                    (WorkflowWorkspacePanels.Preparation.models, workspaceText(languageStore, "models")),
                    (.programs, workspaceText(languageStore, "programs")), (.configuration, consistencyText(languageStore, "tabs.properties"))], helpPrefix: "TAB-WORKFLOW-LEFT-", measurementScope: "workflow-left")
    }

    private var preparationPanel: some View {
        VStack(spacing: 0) {
            if libraryContent == nil, panelsState.preparation != .configuration {
                HStack(spacing: 0) { Spacer(); preparationActions }.frame(height: WorkbenchDesign.Height.control)
            }

            ZStack {
                ForEach(WorkflowWorkspacePanels.Preparation.allCases, id: \.self) { tab in
                    if visitedPreparation.contains(tab) || panelsState.preparation == tab {
                        retained(preparationContent(tab), visible: panelsState.preparation == tab,
                            id: "workflow-preparation-" + tab.rawValue)
                    }
                }
            }
        }
    }
    @ViewBuilder private func preparationContent(_ tab: WorkflowWorkspacePanels.Preparation) -> some View {
        if tab == .configuration { objectInspector }
        else {
            VStack(spacing: 8) {
                if let libraryContent {
                    libraryContent(tab == .programs ? .programs : .nodes, libraryInsertionPoint, { showInspector = false })
                        .environment(\.workflowNodeLibraryActions, AnyView(preparationActions))
                } else if tab == .models {
                    WorkflowNodeLibrary(controller: controller, tagStore: nodeTags, metadata: metadata) { entry in
                        controller.addNode(operationID: entry.operation.id, modelID: entry.model?.id,
                            x: camera.insertionPoint.x, y: camera.insertionPoint.y)
                    }
                } else {
                    WorkflowNodeLibrary(controller:controller,tagStore:nodeTags,metadata:metadata) { entry in
                        controller.addNode(operationID:entry.operation.id,modelID:entry.model?.id,x:camera.insertionPoint.x,y:camera.insertionPoint.y)
                    }
                }
            }
        }
    }
    func manageCustomNodes() { extractSelection = false; toolsPresented = true }
    @ViewBuilder private var preparationActions: some View {
        HStack(spacing: WorkbenchDesign.Space.segmentGap) {
        if panelsState.preparation != .configuration {
            if panelsState.preparation == .programs {
                WorkbenchMenu {
                    WorkbenchMenuAction(layoutText(languageStore, "manageNodes"), action: manageCustomNodes).featureHelp("MENU-FLOW-CUSTOM", language: languageStore)
                } label: { Image(systemName: "ellipsis").frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control) }
                    .help(layoutText(languageStore, "manageNodes")).accessibilityLabel(layoutText(languageStore, "manageNodes"))
                    .accessibilityIdentifier("workflow-program-actions")
            }
            Button { onExpandLibrary?(panelsState.preparation == .programs ? .programs : .nodes, nil, {}, containerNavigation) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control) }
                .disabled(onExpandLibrary == nil).help(layoutText(languageStore, "expandNodes")).accessibilityLabel(layoutText(languageStore, "expandNodes"))
                .accessibilityIdentifier("workflow-expand-nodes")
        }
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
    }
    private var resourceActions: some View {
        HStack(spacing: WorkbenchDesign.Space.segmentGap) {
            Button(action: onImportAsset) { Image(systemName: "square.and.arrow.down").frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control) }
                .disabled(!controller.canEditCanvas).help(layoutText(languageStore, "importAsset")).accessibilityLabel(layoutText(languageStore, "importAsset"))
                .accessibilityIdentifier("workflow-import-asset")
            Button {
                let captured = resourceContext
                onExpandLibrary?(resourceCategory.mode, captured, { if resourceContext == captured { clearLibraryLocation() } }, containerNavigation)
            } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: WorkbenchDesign.Height.control, height: WorkbenchDesign.Height.control) }
                .disabled(onExpandLibrary == nil).help(layoutText(languageStore, "expandAssets")).accessibilityLabel(layoutText(languageStore, "expandAssets"))
                .accessibilityIdentifier("workflow-expand-assets")
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
    }
    func revealLibrary(_ context: WorkflowLibraryContext) {
        if resourceContext == nil { returnResourceCategory = resourceCategory }
        resourceContext = context; resourceCategory = .all; showLibrary = true
    }
    private func clearLibraryLocation() {
        resourceContext = nil
        if let original = returnResourceCategory { resourceCategory = original }
        returnResourceCategory = nil
    }
    private var resourcePanel:some View {
        VStack(spacing:6) {
            HStack(spacing: WorkbenchDesign.Space.segmentGap) {
                let title = resourceContext?.displayName(in: controller, language: languageStore) ?? libraryProjectName
                Text(title)
                    .font(.system(size: WorkbenchDesign.Font.body)).foregroundStyle(.workbenchDetail)
                    .lineLimit(1).truncationMode(.tail).help(title)
                if resourceContext != nil {
                    Button(action: clearLibraryLocation) {
                        Image(systemName: "xmark.circle.fill").font(.system(size: WorkbenchDesign.Icon.compactAction))
                            .frame(width: WorkbenchDesign.Control.compactSide, height: WorkbenchDesign.Control.compactSide)
                    }
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
                    .help(workspaceText(languageStore, "removeRelated"))
                    .accessibilityLabel(workspaceText(languageStore, "removeRelated"))
                    .accessibilityIdentifier("workflow-library-clear-location")
                }
                Spacer(minLength: 0)
                if let libraryHeaderContent {
                    libraryHeaderContent(resourceCategory.mode).environment(\.workflowLibraryContext, resourceContext)
                        .fixedSize(horizontal: true, vertical: true)
                }
            }.frame(height: WorkbenchDesign.Height.control)
            WorkbenchSidebarTabs(title: CommonText.projectAssetLibrary.text(languageStore), selection: $resourceCategory,
                choices: WorkflowResourceCategory.allCases.map { ($0, $0.title(languageStore)) },
                helpPrefix: "WORKSPACE-RESOURCE-", fillsResourceRow: true, measurementScope: "workflow-resource")
            if let context = resourceContext {
                Text(workspaceText(languageStore, context.isCurrent(in: controller) ? "locationQuery" : "locationUnavailable", "", "")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            ZStack {
                ForEach(WorkflowResourceCategory.allCases,id:\.self) { tab in
                    if visitedResources.contains(tab) || resourceCategory == tab {
                        if let libraryContent {
                            retained(libraryContent(tab.mode,libraryInsertionPoint,{showLibrary=false})
                                .environment(\.workflowLibraryContext,resourceContext),visible:resourceCategory == tab,id:"workflow-resource-"+tab.rawValue)
                        } else {
                            retained(WorkflowAssetLibrary(controller:controller,metadata:metadata,onAdd:{project,asset in
                                if controller.graph == nil { controller.addBlankGraph() }
                                guard let target=controller.canvasInsertionTarget() else { return }
                                let point = camera.insertionPoint
                                Task { await controller.addAssetNode(projectID:project,assetID:asset,x:point.x,y:point.y,target:target) }
                            },onImport:onImportAsset,onDropFile:onDropFile),visible:resourceCategory == tab,id:"workflow-resource-"+tab.rawValue)
                        }
                    }
                }
            }
        }
    }
    var selectedResultRun: WorkflowRun? { controller.runs.first { $0.id == panelsState.runID } }
    private var selectedResultRecord: WorkflowPlanCallRecord? { panelsState.record(in: selectedResultRun) }
    private var resultSourceNodes: [WorkflowNode] {
        guard let run = selectedResultRun else { return [] }
        var seen = Set<UUID>()
        return (run.graph.nodes + WorkflowWorkspacePanels.records(in: run).map(\.step.node)).filter { seen.insert($0.id).inserted }
    }
    private var reviewing: Bool {
        reviewTarget != nil && panelsState.output == .node && panelsState.call == reviewTarget &&
            selectedResultRecord?.step.status == .waiting
    }
    var outputPanel: some View {
        VStack(spacing: WorkbenchDesign.Space.gap) {
            if !reviewing {
                WorkbenchSidebarTabs(title: workspaceText(languageStore, "activity"), selection: $panelsState.output, choices: [
                    (WorkflowWorkspacePanels.Output.node, text("workspace.nodeResults", "节点结果")),
                    (.overview, text("workspace.runOverview", "运行总览")),
                    (.batches, workspaceText(languageStore, "batches"))], helpPrefix: "TAB-WORKFLOW-RIGHT-", paintsPlate: false)
                HStack(spacing: WorkbenchDesign.Space.gap) {
                    let label = text("workspace.selectedRun", "所选运行")
                    let fullTitle = selectedResultRun.map {
                        WorkflowHumanPresentation.run($0, in: controller.runs, stages: controller.batchStages, language: languageStore)
                    }
                    Text(label).foregroundStyle(.workbenchDetail).fixedSize()
                    WorkbenchPicker(label, selection: Binding(get: { panelsState.runID }, set: { panelsState.selectRun($0) })) {
                        WorkbenchChoice(text("workspace.chooseRun", "选择运行记录"), value:UUID?.none)
                        WorkbenchChoiceForEach(controller.runs.reversed()) { run in
                            WorkbenchChoice(WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: languageStore), value:Optional(run.id))
                        }
                    }.labelsHidden().lineLimit(1)
                        .accessibilityIdentifier("workflow-result-run")
                        .workbenchHelp("RESULT-RUN", tooltip: fullTitle)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 10)
            }
            ZStack {
                if visitedOutput.contains(.node) || panelsState.output == .node {
                    retained(resultsPanel.buttonStyle(WorkbenchGlassButtonStyle()).textFieldStyle(WorkbenchGlassTextFieldStyle()), visible: panelsState.output == .node, id: "workflow-results-host")
                }
                retained(runOverview.buttonStyle(WorkbenchGlassButtonStyle()).textFieldStyle(WorkbenchGlassTextFieldStyle()), visible: panelsState.output == .overview, id: "workflow-overview-host")
                if panelsState.output == .batches {
                    WorkflowBatchPanel(controller: controller, revealLibrary: revealLibrary, inspect: inspectPending)
                }
            }
        }
    }
    private var resultHelpTarget: String { "result:\(panelsState.runID):\(panelsState.nodeID):\(panelsState.call?.stepID):\(selectedResultRecord?.address)" }
    @ViewBuilder private var resultsPanel: some View {
        if reviewing, let run = selectedResultRun, let record = selectedResultRecord {
            reviewPanel(run, record: record)
        } else {
            resultDetails
        }
    }
    private func reviewPanel(_ run: WorkflowRun, record: WorkflowPlanCallRecord) -> some View {
        let title = WorkflowHumanPresentation.name(record.step.node, in: WorkflowHumanPresentation.nodes(in: run), language: languageStore)
        let source = WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: languageStore)
        let call = WorkflowHumanPresentation.call(record, in: WorkflowWorkspacePanels.records(in: run), language: languageStore)
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.gap) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1).help(title)
                    Text(source + " · " + call).workbenchSheetFont(WorkbenchDesign.Font.caption).lineLimit(1).help(source + " · " + call)
                }
                Spacer(minLength: 0)
                Button(workspaceText(languageStore, "viewReadonly"), systemImage: "arrow.up.right.square") {
                    openCall(run, record: record)
                }.labelStyle(.iconOnly).help(workspaceText(languageStore, "viewReadonly")).disabled(viewerModel == nil)
                Button(text("workspace.nodeResults", "节点结果"), systemImage: "list.bullet") { reviewTarget = nil }
                    .labelStyle(.iconOnly).help(text("workspace.nodeResults", "节点结果"))
            }
            if let task = record.step.humanTask {
                WorkflowReviewForm(task: task, onSaveDraft: { controller.editHumanDraft(stepID: record.id, value: $0) },
                    onSubmit: { value in Task { await controller.decideHuman(stepID: record.id, value: value, expectedTask: task) } },
                    onReject: { Task { await controller.decideHuman(stepID: record.id, value: nil, reject: true, expectedTask: task) } })
                    .disabled(controller.isRunning || isReadOnly)
            } else {
                WorkflowWaitingDecision(controller: controller, step: record.step, readOnly: isReadOnly,
                    preview: controller.preview, flatControls: true, focusedReview: true).disabled(controller.isRunning)
            }
        }.id(record.id).id(record.address).id(ObjectIdentifier(controller))
    }

    private var resultDetails: some View {
        VStack(spacing: 8) {
            HStack(spacing: WorkbenchDesign.Space.gap) {
                WorkbenchPicker(text("workflow.results.node", "查看节点结果"), selection: Binding(get: { panelsState.nodeID }, set: { id in
                    panelsState.nodeID = id; panelsState.call = nil
                })) {
                    WorkbenchChoice(text("workflow.results.choose", "选择节点"), value:UUID?.none)
                    WorkbenchChoiceForEach(resultSourceNodes) { node in WorkbenchChoice(WorkflowHumanPresentation.name(node, in: resultSourceNodes, language: languageStore), value:Optional(node.id)) }
                }.labelsHidden()
                    .help(resultSourceNodes.first(where: { $0.id == panelsState.nodeID }).map {
                        WorkflowHumanPresentation.name($0, in: resultSourceNodes, language: languageStore)
                    } ?? text("workflow.results.choose", "选择节点"))
                Spacer(minLength: 0)
                Toggle(text("workspace.pinResult", "固定查看"), isOn: Binding(get: { panelsState.pinned }, set: { value in
                    if value, let record = selectedResultRecord { panelsState.call = .init(address: record.address, stepID: record.step.id) }
                    panelsState.pinned = value
                })).toggleStyle(WorkbenchCheckboxStyle()).fixedSize()
                    .workbenchHelp("RESULT-PIN", unavailableReason: panelsState.nodeID == nil ? consistencyText(languageStore, "help.reason.result") : nil, target: resultHelpTarget)
                    .disabled(panelsState.nodeID == nil)
            }.padding(.horizontal, 10)
            if let run = selectedResultRun {
                let calls = WorkflowWorkspacePanels.records(in: run).filter { $0.step.node.id == panelsState.nodeID }
                if calls.count > 1 {
                    WorkbenchPicker(text("workspace.call", "具体调用"), selection: Binding(get: { panelsState.call?.stepID }, set: { id in
                        panelsState.call = calls.first(where: { $0.id == id }).map { .init(address: $0.address, stepID: $0.id) }
                    })) {
                        WorkbenchChoice(text("workspace.chooseCall", "请选择一次调用"), value:UUID?.none)
                        WorkbenchChoiceForEach(calls) { call in
                            WorkbenchChoice(WorkflowHumanPresentation.call(call, in: WorkflowWorkspacePanels.records(in: run), language: languageStore), value:Optional(call.id))
                        }
                    }.workbenchHelp("RESULT-CALL", target: resultHelpTarget, tooltip: selectedResultRecord.map {
                        WorkflowHumanPresentation.call($0, in: WorkflowWorkspacePanels.records(in: run), language: languageStore)
                    }).padding(.horizontal, 10)
                }
            }
            if let record = selectedResultRecord {
                WorkbenchScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        if let run = selectedResultRun, WorkflowReviewStatus.allReviewed(run) {
                            Label(WorkflowReviewStatus.title(run, language: languageStore), systemImage: "checkmark.circle").font(.headline)
                        }
                        WorkbenchActionRow(CommonText.showInProjectAssetLibrary.text(languageStore), icon: "tray.full") {
                            revealLibrary(.init(controller: controller, source: .call(.init(address: record.address, stepID: record.id)), name: record.step.node.title + " · " + WorkflowHumanPresentation.call(record, in: selectedResultRun.map(WorkflowWorkspacePanels.records) ?? [], language: languageStore)))
                        }.accessibilityIdentifier("call-locate-results")
                        HStack { Text(record.step.node.title).font(.headline);Spacer();WorkflowStatusBadge(status:record.step.status,comparison:.matching) }
                        if let error=record.step.error { WorkbenchIssueText(raw: error, key: record.step.errorCode, arguments: record.step.errorArguments ?? [:]).foregroundStyle(.red).textSelection(.enabled) }
                        if let value = record.step.outputs["pitch"]?.asset, value.kind == .pitch,
                           let source = record.step.inputs["input"]?.asset, source.kind == .audio,
                           source.projectID == value.projectID {
                            PitchResultCard(controller: controller, reference: value, source: source)
                                .id(record.id)
                        }
                        if WorkflowModelRoutes.isLanguage(record.step.node.operationID) {
                            WorkflowCallLanguageResultView(controller: controller, record: record)
                        }
                        if record.step.status == .waiting,let run=selectedResultRun {
                            Button(workspaceText(languageStore, "viewReadonly"),systemImage:"arrow.up.right.square") { openCall(run,record:record) }
                                .disabled(viewerModel == nil)
                            if let task = record.step.humanTask {
                                WorkflowHumanTaskForm(task: task,
                                    onSaveDraft: { controller.editHumanDraft(stepID: record.id, value: $0) },
                                    onSubmit: { value in Task { await controller.decideHuman(stepID: record.id, value: value, expectedTask: task) } },
                                    onReject: { Task { await controller.decideHuman(stepID: record.id, value: nil, reject: true, expectedTask: task) } }, flatControls: true)
                                    .id(record.id).disabled(controller.isRunning || isReadOnly)
                            } else {
                                WorkflowWaitingDecision(controller: controller, step: record.step, readOnly: isReadOnly,
                                    preview: controller.preview, flatControls: true).id(record.id).disabled(controller.isRunning)
                            }
                        }
                        ForEach(record.step.outputs.keys.sorted(),id:\.self) { port in
                            if let value=record.step.outputs[port] {
                                HStack {
                                    let node = record.step.node
                                    let definition = controller.registry.definition(for: node, tools: controller.tools)
                                    let title = WorkflowCanvasPresentation.resultTitle(node: node, definition: definition,
                                        port: port, status: record.step.status, language: languageStore)
                                    Button(title, systemImage: "arrow.up.right.square") {
                                        openValue(value,.init(address:record.address,stepID:record.id),record.step.node.title, port: port)
                                    }
                                    if let ref=value.asset,ref.kind == .text {
                                        Button(text("workflow.action.returnText","返回文稿")) { guarded { onReturnText(ref) }() }.disabled(isReadOnly)
                                    }
                                }
                            }
                        }
                        if record.step.status == .partial {
                            Button(text("workflow.action.retryFailedCandidates","重试失败候选")) { Task { await controller.retryFailedCandidates(stepID:record.id) } }.disabled(isReadOnly || controller.isRunning)
                        }
                        if controller.canRerunCall(record) {
                            Button(text("workflow.scope.rerunCall","重新运行具体调用")) { pendingHistoryRetry = .init(address:record.address,stepID:record.id) }
                                .disabled(isReadOnly || controller.isRunning || controller.hasPendingSaves)
                        }
                        DisclosureGroup(text("workspace.recordedDetails","当时的输入与参数")) {
                            ForEach(record.step.inputs.keys.sorted(),id:\.self) { port in
                                if let value=record.step.inputs[port] {
                                    let label = inputTitle(record.step.node, port: port)
                                    Button(label,systemImage:"arrow.up.right.square") { openValue(value,.init(address:record.address,stepID:record.id),record.step.node.title+" · "+label, port: port, side: .input) }
                                }
                            }
                            Text(String(describing:record.step.node.parameters)).workbenchSheetFont(WorkbenchDesign.Font.caption).textSelection(.enabled)
                        }
                        LowMemoryExecutionDetails(records: record.step.executionRecords ?? [])
                        WorkflowTechnicalDetails(value:String(describing:record.address)+"\n"+record.id.uuidString)
                    }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
                }
            } else {
                ContentUnavailableView(text("workspace.noResult", "此范围没有所选结果"), systemImage: "doc.text.magnifyingglass",
                    description: Text(text("workspace.noResultDetail", "请选择运行与具体调用。节点可能未参与此运行，或固定对象已不可访问；不会替换为其他运行。")))
            }
        }
    }
    private func runOutputButton(_ output: WorkflowHumanPresentation.Output, in run: WorkflowRun) -> some View {
        let node = output.call.step.node
        let definition = controller.registry.definition(for: node, tools: controller.tools)
        let title = WorkflowCanvasPresentation.resultTitle(node: node, definition: definition,
            port: output.port, status: output.call.step.status, language: languageStore)
        return Button(WorkflowHumanPresentation.name(node, in: WorkflowHumanPresentation.nodes(in: run),
            language: languageStore) + " · " + title, systemImage: "arrow.up.right.square") {
            openValue(output.value,.init(address:output.call.address,stepID:output.call.id),output.call.step.node.title, port: output.port)
        }
    }

    private var runOverview: some View {
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let run = selectedResultRun {
                    WorkbenchActionRow(CommonText.showInProjectAssetLibrary.text(languageStore), icon: "tray.full") {
                        revealLibrary(.init(controller: controller, source: .run(run.id), name: WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: languageStore)))
                    }.accessibilityIdentifier("run-locate-results")
                    Text(run.graph.name).font(.headline)
                    Text(WorkflowReviewStatus.title(run, language: languageStore)).font(.title3)
                    Text(run.graph.nodes.first(where: { $0.id == run.targetNodeID })?.title ?? text("workspace.unavailableTarget", "目标已不可访问")).font(.callout)
                    if let issue = run.planCheckpoint?.error {
                        let ended = [.cancelled, .rejected].contains(run.status) && run.planCheckpoint?.state == .cancelled && run.planCheckpoint?.records.contains { $0.step.humanTask?.rejected == true } == true
                        WorkbenchIssueText(raw: issue, key: ended ? "workflow.human.ended" : (run.planCheckpoint?.errorCode ?? run.planCheckpoint?.saveErrorCode),
                            arguments: (run.planCheckpoint?.errorCode == nil ? run.planCheckpoint?.saveErrorArguments : run.planCheckpoint?.errorArguments) ?? [:]).foregroundStyle(.red)
                        if run.planCheckpoint?.errorCode != nil, let saveCode = run.planCheckpoint?.saveErrorCode {
                            WorkbenchIssueText(raw: "", key: saveCode, arguments: run.planCheckpoint?.saveErrorArguments ?? [:]).foregroundStyle(.red)
                        }
                    }
                    if WorkflowCanvasPresentation.canResume(run.status) { recoveryActions(run) }
                    let all = WorkflowHumanPresentation.outputs(run)
                    let finals = WorkflowHumanPresentation.finalOutputs(run, among: all)
                    let finalIDs = Set(finals.map(\.id))
                    let others = all.filter { !finalIDs.contains($0.id) }
                    if !finals.isEmpty {
                        Text(text("workspace.finalOutputs", "最终结果")).font(.headline)
                        ForEach(finals) { output in
                            runOutputButton(output, in: run)
                            if WorkflowModelRoutes.isLanguage(output.call.step.node.operationID) {
                                WorkflowCallLanguageResultView(controller: controller, record: output.call)
                            } else if let reference = output.value.asset ?? output.value.candidates.compactMap(\.asset).first {
                                WorkflowAssetPreview(controller: controller, reference: reference)
                            }
                        }
                    }
                    if !others.isEmpty {
                        DisclosureGroup(text("workspace.otherOutputs", "中间结果与原始数据")) {
                            ForEach(others) { output in runOutputButton(output, in: run) }
                        }.id("outputs-" + run.id.uuidString)
                    }
                    DisclosureGroup(text("workspace.recordSteps", "运行步骤")) {
                        ForEach(WorkflowWorkspacePanels.records(in: run)) { record in
                            Button {
                                if record.step.status == .waiting, run.status != .saving, run.planCheckpoint?.state != .paused {
                                    inspectPending(run, call: record)
                                    return
                                }
                                panelsState.selectResult(node: record.step.node.id, call: .init(address: record.address, stepID: record.id))
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) { Text(WorkflowHumanPresentation.name(record.step.node, in: WorkflowHumanPresentation.nodes(in: run), language: languageStore)); Text(WorkflowHumanPresentation.call(record, in: WorkflowWorkspacePanels.records(in: run), language: languageStore)).workbenchSheetFont(WorkbenchDesign.Font.caption) }
                                    Spacer()
                                    WorkflowStatusBadge(status: record.step.status, comparison: .matching)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                    .background(.primary.opacity(0.035), in: WorkbenchControlShape.rounded(8))
                            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .rounded(8), hoverOpacity: WorkbenchDesign.Ink.hover))
                        }
                    }.id(run.id)
                } else {
                    Text(text("workspace.chooseRun", "选择运行记录")).foregroundStyle(.workbenchDetail)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
        }
    }
}
