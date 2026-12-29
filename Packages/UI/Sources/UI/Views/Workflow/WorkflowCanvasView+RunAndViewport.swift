import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

private extension WorkflowProgressMessage {
    var showsLowMemory: Bool { code == "phase.lowMemoryExecution" || code == "lowMemorySteps" }
}

extension WorkflowCanvasView {
    func dropItem(_ value: WorkflowCanvasTransfer, _ point: CGPoint) -> Bool {
        guard controller.canEditCanvas else { return false }
        switch value {
        case .operation(let id, let model):
            guard controller.registry.operation(id) != nil else { return false }
            controller.addNode(operationID: id, modelID: model, x: point.x, y: point.y)
            return controller.errorMessage == nil
        case .asset, .assetInstance:
            guard let identity = WorkflowCanvasAssetIdentity.payload(value) else { return false }
            return dropAsset(project: identity.project, instance: identity.instance,
                asset: identity.asset, point: point)
        case .tool(let reference):
            guard let tool = controller.tools.first(where: { $0.id == reference.id && $0.version == reference.version && (try? WorkflowPlanCompiler.digest($0)) == reference.digest }) else { return false }
            controller.addTool(tool, x: point.x, y: point.y)
            return controller.errorMessage == nil
        case .library, .libraryItems:
            guard let payload = value.libraryPayload, let target = controller.canvasInsertionTarget(), controller.assetLibraryOwner == payload.owner else { return false }
            Task {
                do {
                    let sources = try await controller.resolveLibraryDrop(payload.items, owner: payload.owner, target: target)
                    try await controller.insertLibrarySources(sources, owner: payload.owner, target: target, x: point.x, y: point.y) }
                catch { controller.reportIssue(.init(presenting: error, fallbackCode: "container.issue.actionFailed")) }
            }
            return true
        case .output: return false
        }
    }

    private func dropAsset(project: UUID, instance: UUID?, asset: UUID, point: CGPoint) -> Bool {
        guard let target = controller.canvasInsertionTarget() else { return false }
        if let onSharedAssetDrop {
            return onSharedAssetDrop(project, instance, asset, point, target)
        }
        guard WorkflowCanvasAssetIdentity.acceptsOwnProject(
            projectID: project, instanceID: instance, assetID: asset,
            currentProjectID: controller.projectID, currentInstanceID: controller.projectInstanceID,
            acceptsLegacyAsset: acceptsLegacyAsset),
            controller.availableAssets.contains(where: { $0.id == asset }) else { return false }
        Task { await controller.addAssetNode(projectID: project, assetID: asset,
            x: point.x, y: point.y, target: target) }
        return true
    }

    var bodyBreadcrumb: String {
        guard let root = controller.rootGraph else { return "" }
        return controller.bodyPath.indices.compactMap { index in
            let path = Array(controller.bodyPath.prefix(index))
            guard let parent = try? WorkflowGraphEditing.body(in: root, path: path),
                  let node = parent.nodes.first(where: { $0.id == controller.bodyPath[index].nodeID }) else { return nil }
            return WorkflowHumanPresentation.name(node, in: parent.nodes, language: languageStore)
        }.joined(separator: " / ")
    }

    private var runHelpReason: String? {
        if let reason = canvasHelpReason(controller, language: languageStore) { return reason }
        if !controller.bodyPath.isEmpty { return consistencyText(languageStore, "help.reason.body") }
        if controller.graph?.nodes.isEmpty != false { return workflowText(languageStore, "workflow.start.empty") }
        return nil
    }
    var runContext: WorkflowRunTarget.Context { .init(controller) }
    var validRunTarget: WorkflowNode? {
        guard let graph = controller.graph else { return nil }
        let chosen = runTarget?.context == runContext ? runTarget?.nodeID : nil
        let id = WorkflowRunEndpoint.resolve(chosen, ids: graph.nodes.map(\.id), sources: Set(graph.connections.map(\.sourceNode)))
        return graph.nodes.first { $0.id == id }
    }
    private func endpointRow(_ node: WorkflowNode) -> WorkbenchMenuRows {
        let context = runContext
        return WorkbenchMenuAction(WorkflowHumanPresentation.name(node, in: controller.graph?.nodes ?? [], language: languageStore)) {
            guard context == runContext, controller.canEditCanvas,
                  controller.graph?.nodes.contains(where: { $0.id == node.id }) == true else { return }
            planNodeRange(node.id, mode: runRange)
        }
    }
    func setRunTarget(_ id: UUID) {
        guard controller.graph?.nodes.contains(where: { $0.id == id }) == true else { return }
        runTarget = WorkflowRunTarget(context: runContext, nodeID: id)
        viewStates.rememberTarget(id, for: viewContext)
        runPreview = nil;workspaceDraft=nil;planInputLabels=[:];runOptions.choices=[:]
    }
    func setRunRange(_ value:Int) {
        runRange=value;runPreview=nil;workspaceDraft=nil;planInputLabels=[:];runOptions.choices=[:]
    }
    func inputTitle(_ node: WorkflowNode, port: String) -> String {
        let definition = controller.registry.definition(for: node, tools: controller.tools)
        return WorkflowCanvasPresentation.portTitle(operationID: node.operationID, portID: port,
            fallback: definition?.inputs.first { $0.id == port }?.title ?? port, input: true, language: languageStore)
    }
    private var recoveryRuns: [WorkflowRun] {
        controller.runs.reversed().filter { WorkflowCanvasPresentation.canResume($0.status) }
    }
    private var recoveryRun: WorkflowRun? {
        if let selectedResultRun, WorkflowCanvasPresentation.canResume(selectedResultRun.status) { return selectedResultRun }
        return recoveryRuns.count == 1 ? recoveryRuns.first : nil
    }
    var canvasCommands: WorkbenchCanvasCommands {
        let context = runContext
        func action(_ key: String, enabled: Bool = true, editing: Bool = false, _ perform: @escaping () -> Void) -> WorkbenchGenerationCommand {
            .init(title: workflowText(languageStore, key), isEnabled: enabled && contentVisible && !toolsPresented && !interfacePresented) {
                guard commandScope.permitsCommands, contentVisible, context == runContext, !toolsPresented, !interfacePresented,
                      NSApp.keyWindow?.attachedSheet == nil, !editing || !(NSApp.keyWindow?.firstResponder is NSTextView) else { return }
                perform()
            }
        }
        var commands = WorkbenchCanvasCommands(edit: [
            action("workflow.action.undo", enabled: controller.canEditCanvas && controller.canUndo, editing: true) { controller.undo() },
            action("workflow.action.redo", enabled: controller.canEditCanvas && controller.canRedo, editing: true) { controller.redo() },
            action("workflow.selection.all", editing: true) { controller.selectedNodeID = nil; selectedConnectionID = nil; controller.selectedNodeIDs = Set(controller.graph?.nodes.map(\.id) ?? []) },
            action("workflow.selection.clear", editing: true) { controller.selectedNodeID = nil; controller.selectedNodeIDs = []; selectedConnectionID = nil }
        ], legend: action("refinement.workflow.typeLegend") { portLegendPresented = true })
        commands.createCustomNode = action("refinement.workflow.extractSelection", enabled: controller.canEditCanvas && !selectedNodes.isEmpty, editing: true) {
            if let node = selectedNodes.first, selectedNodes.count == 1 { controller.selectedNodeIDs = [node.id] }
            extractSelection = true; toolsPresented = true
        }
        commands.scope = commandScope
        commands.controllerID = ObjectIdentifier(controller)
        commands.documentDescription = publishDocumentDescription
        commands.navigationContextID = canvasMenuContext
        commands.sidebars = [action("systemMenu." + (showInspector ? "hideLeft" : "showLeft")) { showInspector.toggle() },
                             action("systemMenu." + (showLibrary ? "hideRight" : "showRight")) { showLibrary.toggle() }]
        // Do not read the observable zoom here: this provider is on the retained
        // page, while only the camera leaf subscribes to continuous zoom updates.
        commands.zoom = [action(CommonText.zoomInCanvas.rawValue, enabled: !viewportInteractionLocked) { changeMenuZoom(multiplier: 1.2) },
                         action(CommonText.zoomOutCanvas.rawValue, enabled: !viewportInteractionLocked) { changeMenuZoom(multiplier: 1 / 1.2) },
                         action("systemMenu.actualSize", enabled: !viewportInteractionLocked) { changeMenuZoom(actual: true) },
                         action("systemMenu.fit", enabled: !viewportInteractionLocked && camera.hasViewport) { if let canvasViewport = camera.viewport { fitAllNodes(targetWidth: canvasViewport.clip.width) } }]
        commands.run = action("workflow.dock.run", enabled: !controller.isRunning && !controller.hasPendingSaves && validRunTarget != nil && controller.canEditCanvas && controller.bodyPath.isEmpty) {
            if let target = validRunTarget { presentWorkspacePlan(target.id, mode: runRange) }
        }
        commands.settings = action("systemMenu.runSettings", enabled: !controller.isRunning && !controller.hasPendingSaves) { toggleRunSettings() }
        let activeRun = controller.activePresentationRun?.id
        commands.pause = action(controller.activeBatchID != nil ? "metadata.panel.workspace.batchPauseReview" : "systemMenu.pause", enabled: controller.isRunning && controller.canPausePresentation && controller.activePresentationRun?.status != .cancelling) { if let activeRun, controller.activePresentationRun?.id == activeRun, controller.isRunning && controller.canPausePresentation && controller.activePresentationRun?.status != .cancelling { controller.pause() } }
        let recovery = WorkflowDockRecovery.capture(controller)
        let batchRecovery = recovery.soleTarget.map { if case .stage = $0 { return true }; return false } ?? false
        commands.resume = action(batchRecovery ? "metadata.panel.workspace.resumeQueue" : "systemMenu.resume", enabled: !isReadOnly && !controller.isRunning && !controller.hasPendingSaves && !recovery.targets.isEmpty) {
            WorkflowDockRecovery.perform(recovery, stopping: false, controller: controller, showRecords: showRecoveryRecords)
        }
        commands.stop = action(controller.activeBatchID != nil ? "metadata.panel.workspace.batchCancel" : batchRecovery ? "workflow.dock.stopRemaining" : "systemMenu.stop", enabled: !controller.isSaving && controller.activePresentationRun?.status != .cancelling && (controller.isRunning || (!isReadOnly && !recovery.targets.isEmpty))) {
            if let activeRun {
                Task { if controller.isRunning && controller.activePresentationRun?.id == activeRun && context == runContext { await controller.cancel() } }
            } else { WorkflowDockRecovery.perform(recovery, stopping: true, controller: controller, showRecords: showRecoveryRecords) }
        }
        if controller.hasPendingSaves {
            let pending = pendingSavingTargets
            commands.retrySave = action("systemMenu.retrySave", enabled: !controller.isRunning && !controller.isSaving) {
                if pending.isEmpty { Task { guard context == runContext else { return }; await controller.save() } }
                else { retryPendingSaving(pending, context: context) }
            }
        }
        commands.workflow = [action("systemMenu.blankFlow", enabled: controller.canEditCanvas) { controller.addBlankGraph() },
            action("workflow.language.interface", enabled: controller.graph != nil && controller.canEditCanvas) { interfacePresented = true },
            action("layoutInteraction.exportLocation", enabled: destinationEnabled && controller.readOnlyReason == nil && !controller.isSaving, guarded(onDestination)),
            action("layoutInteraction.addDocument", enabled: controller.canEditCanvas && publishDocumentDescription != nil, guarded(onPublishText))]
        commands.manageNodes = action("layoutInteraction.manageNodes", manageCustomNodes)
        commands.workflowChoices = controller.graphs.map { graph in
            let change = action("workflow.management.switch") {
                guard controller.graphs.contains(where: { $0.id == graph.id }) else { return }
                rememberViewContext(); controller.selectedGraphID = graph.id
            }
            return .init(.init(title: graph.name, isEnabled: change.isEnabled, action: change.action), selected: controller.selectedGraphID == graph.id)
        }
        commands.save = sharedSaveCommand ?? action("layoutInteraction.save", enabled: !isReadOnly && !controller.isSaving) { Task { await controller.save() } }
        func template(_ example: WorkflowExampleChoice) -> WorkbenchGenerationCommand {
            let command = action("systemMenu.templates", enabled: controller.canAddExample(example.rawValue)) {
                controller.addExample(example.rawValue)
            }
            return .init(title: example.title(languageStore), isEnabled: command.isEnabled, action: command.action)
        }
        commands.templates = [.textToImage, .text, .image, .file, .container, .containerImages].map(template)
        for example in [WorkflowLanguageExample.images, .multimodal, .music, .data] {
            commands.templates.append(action("workflow.language.example." + example.rawValue,
                enabled: controller.canAddLanguageExample(example)) { controller.addLanguageExample(example) })
        }
        commands.templates.append(template(.template))
        for combination in WorkflowCombination.allCases where combination.supported(in: controller.registry) {
            if commands.combinationStart == nil { commands.combinationStart = commands.templates.count }
            commands.templates.append(action(combination.titleKey, enabled: controller.canEditCanvas) {
                controller.addCombination(combination)
            })
        }
        return commands
    }
    func userChangedZoom() {
        camera.pendingFirstFit = nil
        camera.restoringCenter = nil; navigationRequest = nil
        rememberViewContext()
    }
    private func changeMenuZoom(multiplier: CGFloat = 1, actual: Bool = false) {
        guard camera.owner == ObjectIdentifier(controller), camera.context == viewContext else { return }
        camera.restoringCenter = nil; navigationRequest = nil
        camera.zoom = actual ? 1 : WorkflowCanvasLayoutPolicy.restoredZoom(camera.zoom * multiplier)
        rememberViewContext()
    }
    private func toggleRunSettings() { runSettingsVisible.toggle(); workspaceDraft = nil; activityVisible = false }
    private func showRecoveryRecords() { activityVisible = true; recordsDetail = false; workspaceDraft = nil; runSettingsVisible = false }
    struct SavingTarget: Hashable { let run: UUID; let stage: UUID? }
    var pendingSavingTargets: Set<SavingTarget> {
        Set(controller.runs.filter { $0.status == .saving || $0.id == controller.pendingPausedStopRunID }.map { run in
            SavingTarget(run: run.id, stage: controller.batchStages.first { $0.attempts.contains { $0.runID == run.id } }?.id)
        })
    }
    private func retryPendingSaving(_ expected: Set<SavingTarget>, context: WorkflowRunTarget.Context) {
        guard context == runContext, !controller.isRunning, !controller.isSaving else { return }
        guard expected == pendingSavingTargets, expected.count == 1, let target = expected.first else { showRecoveryRecords(); return }
        Task {
            guard context == runContext, expected == pendingSavingTargets, !controller.isRunning, !controller.isSaving else { return }
            if let stage = target.stage { await controller.retryBatchSaving(stage) }
            else { await controller.retryRunSaving(runID: target.run) }
        }
    }
    var portLegend: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(WorkflowPortStyle.legend.indices, id: \.self) { index in
                let entry = WorkflowPortStyle.legend[index]
                HStack(spacing: 8) {
                    Circle().fill(WorkflowPortStyle.color(for: entry.port)).frame(width: 10, height: 10)
                    Text(workflowText(languageStore, "refinement.workflow.legend." + entry.key, fallback: entry.fallback))
                }
            }
        }.padding(14)
    }
    private func dockText(_ key: String) -> String { text("workflow.dock." + key, "") }
    private var pendingCalls: [WorkflowPlanCallRecord] {
        // Records lists newest runs first. Keep the executor's order inside each run.
        controller.runs.reversed().flatMap { run -> [WorkflowPlanCallRecord] in
            guard WorkflowCanvasPresentation.canResume(run.status), run.status != .saving,
                  run.planCheckpoint?.state != .paused else { return [] }
            let calls = WorkflowWorkspacePanels.records(in: run).filter { $0.step.status == .waiting }
            guard !calls.isEmpty, let root = controller.rootGraph,
                  controller.presentationRootGraphID(for: run.id) == root.id else { return [] }
            if let attempt = controller.batchStages.lazy.flatMap(\.attempts).first(where: { $0.runID == run.id }) {
                return WorkflowBatchPanel.pendingReviews(in: run, attempt: attempt)
            }
            guard run.scope?.originCall != nil || run.graph.revision == root.revision else { return [] }
            return calls
        }
    }
    private var reviewedRun: WorkflowRun? {
        // Never route a batch parent into resume(runID:). Its continuation owns a new stage.
        let target = panelsState.runID == nil ? recoveryRun : selectedResultRun
        guard let run = target, WorkflowReviewStatus.allReviewed(run),
              !controller.runs.contains(where: { $0.batchParent?.runID == run.id }),
              let root = controller.rootGraph, controller.presentationRootGraphID(for: run.id) == root.id,
              controller.bodyPath.isEmpty else { return nil }
        if isBatchRun(run.id) {
            guard controller.batchContinuationIssue(run.id) == nil else { return nil }
        } else if run.scope?.originCall == nil, run.graph.revision != root.revision { return nil }
        return run
    }
    private func runningSummary(fallback: String) -> String {
        if controller.activePresentationRun?.status == .cancelling { return dockText("cancelling") }
        if controller.isSaving { return workflowText(languageStore, "workflow.status.savingNow") }
        if let pending = controller.pausePendingPresentation {
            return workflowProgressText(.init(pending), language: languageStore)
        }
        return controller.progressPresentation.map { workflowProgressText($0, language: languageStore) }
            ?? (controller.progressMessage.isEmpty ? fallback : workflowRecoveryProgressText(controller.progressMessage, language: languageStore))
    }
    private var currentDockRun: WorkflowRun? {
        WorkflowDockRecovery.lastRun(in: controller.runs, root: controller.rootGraph?.id) {
            controller.presentationRootGraphID(for: $0)
        }
    }
    private func belongsToPage(_ id: UUID) -> Bool {
        guard let graph = controller.rootGraph else { return false }
        return controller.presentationRootGraphID(for: id) == graph.id
    }
    private var runningHere: Bool {
        controller.isRunning && controller.activePresentationRun.map { belongsToPage($0.id) } == true
    }
    private func dockSummary(pendingCount: Int) -> String {
        if runningHere { return runningSummary(fallback: dockText("running")) }
        if controller.hasPendingSaves { return controller.hasSaveFailure ? workflowText(languageStore, "workflow.save.failed") : dockText("savePending") }
        let pausedQueues = WorkflowDockRecovery.pausedQueues(controller).filter { stage in
            stage.attempts.contains { belongsToPage($0.runID) }
        }
        if let stage = pausedQueues.first {
            return dockText("paused") + " · " + (pausedQueues.count == 1 ? WorkflowHumanPresentation.stage(stage, language: languageStore) : String(pausedQueues.count))
        }
        if pendingCount > 0 { return dockText("waiting") + " · \(pendingCount)" }
        if let run = recoveryRun, belongsToPage(run.id), run.planCheckpoint?.state == .paused { return dockText("paused") + " · " + run.graph.name }
        if reviewedRun != nil { return workflowText(languageStore, "close04.run.allReviewed") }
        return WorkflowDockRecovery.summary(currentDockRun, language: languageStore)
    }
    private var targetSummary: String {
        guard let target = validRunTarget else {
            return workflowText(languageStore, controller.graph?.nodes.isEmpty == false ? "workflow.start.choose" : "workflow.start.empty")
        }
        if runRange == 0 {
            let name = WorkflowHumanPresentation.name(target, in: controller.graph?.nodes ?? [], language: languageStore)
            return workflowText(languageStore, "workflow.start.to", arguments: ["node": name])
        }
        return dockText("range." + String(runRange)) + " · " + target.title
    }
    private func openRecords() {
        // Paused queues keep both dock controls. The counted Records button can
        // still open a pending call directly without dispatching the queue.
        if !activityVisible, !controller.isRunning, !controller.hasPendingSaves,
           !WorkflowDockRecovery.capture(controller).targets.isEmpty,
           let call = pendingCalls.first, let run = controller.runs.first(where: { $0.id == call.address.runID }) {
            inspectPending(run, call: call)
            return
        }
        activityVisible.toggle(); recordsDetail = false; workspaceDraft = nil; runSettingsVisible = false
    }
    private func inspectRun(_ run: WorkflowRun) {
        panelsState.selectRun(run.id); panelsState.output = .overview
        recordsDetail = true; activityVisible = true; workspaceDraft = nil; runSettingsVisible = false
    }
    var runDock: some View {
        let pending = pendingCalls
        let summary = dockSummary(pendingCount: pending.count)
        let minimumScale = min(1, WorkbenchDesign.Font.body / CGFloat(displayPreferences.textPointSize))
        return HStack(spacing: WorkbenchDesign.Space.compactInset) {
            Text(summary).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).lineLimit(1)
                .help(runningHere && controller.progressPresentation?.showsLowMemory == true ? workflowText(languageStore, "memory.runningHelp") : summary + " · " + targetSummary)
                .padding(.trailing, WorkbenchDesign.Space.iconLabelGap).layoutPriority(-1)
                .accessibilityIdentifier("workflow-run-summary")
            dockMainAction(firstPending: pending.first)
                .lineLimit(1).minimumScaleFactor(minimumScale)
            let recordsTitle = dockText("records") + (pending.isEmpty ? "" : " · \(pending.count)")
            Button { openRecords() } label: {
                Text(recordsTitle).help(recordsTitle)
                    .lineLimit(1).padding(.horizontal, WorkbenchDesign.Space.wideLabelInset).frame(minHeight: WorkbenchDesign.Workflow.runControlHeight)
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover)).fixedSize()
                .accessibilityIdentifier("workflow-records")
        }.workbenchSheetFont(WorkbenchDesign.Font.body)
            .padding(.leading, WorkbenchDesign.Space.groupInset).padding(.trailing, WorkbenchDesign.Space.iconLabelGap).frame(minHeight: WorkbenchDesign.Height.runDock)
            // A container without its own shape keeps the first width it reported, and the
            // summary's width changes with the workflow.
            .workbenchPanel(in: Capsule()).accessibilityElement(children: .contain)
            .contentShape(.accessibility, Rectangle()).accessibilityIdentifier("workflow-run-dock")
    }
    @ViewBuilder private func dockMainAction(firstPending: WorkflowPlanCallRecord?) -> some View {
        if controller.isRunning {
            let stopping = controller.activePresentationRun?.status == .cancelling
            HStack(spacing: WorkbenchDesign.Space.compactInset) {
                Button(controller.activeBatchID != nil ? workspaceText(languageStore, "batchPauseReview") : dockText("pause")) { controller.pause() }
                    .help(controller.activeBatchID != nil ? workspaceText(languageStore, "batchPauseReview.help") : workflowText(languageStore, "workflow.run.pauseHelp"))
                    .disabled(stopping || !controller.canPausePresentation)
                Button(controller.activeBatchID != nil ? workspaceText(languageStore, "batchCancel") : dockText("stop")) { Task { await controller.cancel() } }
                    .help(controller.activeBatchID != nil ? workspaceText(languageStore, "batchCancel.help") : dockText("stop"))
                    .disabled(stopping || controller.isSaving)
                    .foregroundStyle(.red).accessibilityIdentifier("workflow-cancel")
            }.buttonStyle(WorkflowDockButtonStyle())
        } else if controller.hasPendingSaves {
            let pending = pendingSavingTargets, context = runContext
            Button(CommonText.retrySaving.text(languageStore)) { retryPendingSaving(pending, context: context) }.buttonStyle(WorkflowDockButtonStyle())
                .help(workspaceText(languageStore, "saveOnly.help"))
        } else if !WorkflowDockRecovery.capture(controller).targets.isEmpty {
            WorkflowPausedBatchControls(controller: controller) {
                activityVisible = true; recordsDetail = false; workspaceDraft = nil; runSettingsVisible = false
            }.disabled(isReadOnly)
        } else if let call = firstPending {
            let assets = WorkflowBatchPanel.reviewActionKey(for: call.step, registry: controller.registry) == "reviewGate"
            let context = runContext
            Button(dockText(assets ? "reviewAssets" : "reviewHuman")) {
                guard context == runContext, !controller.isRunning, !controller.hasPendingSaves,
                      let run = controller.runs.first(where: { $0.id == call.address.runID }) else { return }
                inspectPending(run, call: call)
            }.buttonStyle(WorkflowDockButtonStyle())
                .accessibilityIdentifier("workflow-review-first")
        } else if let run = reviewedRun {
            HStack(spacing: WorkbenchDesign.Space.compactInset) {
                let context = runContext
                let batch = isBatchRun(run.id)
                Button(consistencyText(languageStore, "DECISION-CONTINUE")) {
                    Task { await continueReviewed(run.id, batch: batch, context: context) }
                }.buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(isReadOnly || controller.isSaving)
                    .help(batch ? workspaceText(languageStore, "continueSelected") : consistencyText(languageStore, "DECISION-CONTINUE"))
                    .accessibilityIdentifier("workflow-continue-reviewed")
                runSettingsButton
            }
        } else {
            HStack(spacing: 0) {
                let runLabel = HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                        Image(systemName: "play.fill").font(.system(size: WorkbenchDesign.Icon.small))
                        Text(dockText("run"))
                    }.padding(.leading, WorkbenchDesign.Space.wideLabelInset).padding(.trailing, WorkbenchDesign.Space.labelInset).frame(minHeight: WorkbenchDesign.Workflow.runControlHeight)
                Group {
                    if let graph = controller.graph, !graph.nodes.isEmpty, validRunTarget == nil {
                        let sources = Set(graph.connections.map(\.sourceNode))
                        WorkbenchMenu(dockText("run"), keyboardFocusable: true) {
                            WorkbenchMenuForEach(graph.nodes.filter { !sources.contains($0.id) }) { endpointRow($0) }
                            WorkbenchMenuDivider()
                            WorkbenchMenuForEach(graph.nodes.filter { sources.contains($0.id) }) { endpointRow($0) }
                        } label: { runLabel }
                    } else {
                        Button { if let target = validRunTarget { presentWorkspacePlan(target.id, mode: runRange) } } label: { runLabel }
                    }
                }.disabled(controller.graph?.nodes.isEmpty != false || !controller.canEditCanvas || !controller.bodyPath.isEmpty)
                    .buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                    .help(runHelpReason ?? dockText("run"))
                    .accessibilityHint(runHelpReason ?? "")
                    .accessibilityIdentifier("workflow-run")
                WorkbenchDivider(axis: .vertical)
                    .frame(height: WorkbenchDesign.Workflow.runControlHeight)
                runSettingsButton
            }
                .background(palette.ink(WorkbenchDesign.Ink.listSelected), in: Capsule())
        }
    }
    private func continueReviewed(_ id: UUID, batch: Bool, context: WorkflowRunTarget.Context) async {
        guard context == runContext, reviewedRun?.id == id, pendingCalls.isEmpty,
              isBatchRun(id) == batch, WorkflowDockRecovery.capture(controller).targets.isEmpty,
              !isReadOnly, !controller.isRunning, !controller.isSaving, !controller.hasPendingSaves else { return }
        if batch {
            // The existing selection and confirmation remain explicit.
            panelsState.selectRun(id)
            panelsState.output = .batches
            activityVisible = true; recordsDetail = true
            workspaceDraft = nil; runSettingsVisible = false
        } else {
            await controller.resume(runID: id)
        }
    }
    private var runSettingsButton: some View {
        Button(action: toggleRunSettings) {
            Image(systemName: "chevron.down").font(.system(size: WorkbenchDesign.Icon.chevron))
                .frame(minWidth: WorkbenchDesign.Workflow.runDisclosureWidth, minHeight: WorkbenchDesign.Workflow.runControlHeight)
        }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle, hoverOpacity: WorkbenchDesign.Ink.hover))
            .accessibilityLabel(dockText("settings")).accessibilityIdentifier("workflow-run-settings")
    }
    var runSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(dockText("settings")).font(.headline)
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    WorkbenchPicker(dockText("target"), selection: Binding(get: { validRunTarget?.id }, set: { id in
                        if let id { setRunTarget(id) } else { runTarget = nil; viewStates.rememberTarget(nil, for: viewContext); workspaceDraft = nil; runOptions.choices = [:] }
                    })) {
                        WorkbenchChoice(dockText("chooseTarget"), value: UUID?.none)
                        WorkbenchChoiceForEach(controller.graph?.nodes ?? []) { node in
                            WorkbenchChoice(WorkflowHumanPresentation.name(node, in: controller.graph?.nodes ?? [], language: languageStore), value: Optional(node.id))
                        }
                    }.accessibilityIdentifier("workflow-run-target")
                    Picker(dockText("range"), selection: Binding(get: { runRange }, set: setRunRange)) {
                        ForEach(0..<4) { mode in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(dockText("range." + String(mode)))
                                Text(dockText("rangeHelp." + String(mode))).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                            }.tag(mode)
                        }
                    }.pickerStyle(.radioGroup).labelsHidden().accessibilityIdentifier("workflow-run-range")
                    WorkbenchDivider()
                    Toggle(workspaceText(languageStore, "batchGenerate"), isOn: $runOptions.batch)
                        .toggleStyle(WorkbenchCheckboxStyle())
                    if runOptions.batch {
                        Stepper(workspaceText(languageStore, "stageCount") + " \(runOptions.repetitions)", value: $runOptions.repetitions, in: 1...64)
                    }
                    DisclosureGroup(workspaceText(languageStore, "seedStrategy")) {
                        Picker(workspaceText(languageStore, "seedStrategy"), selection: $runOptions.seedStrategy) {
                            Text(workspaceText(languageStore, "seedFixed")).tag(WorkflowBatchSeedStrategy.fixed)
                            Text(workspaceText(languageStore, "seedAutomatic")).tag(WorkflowBatchSeedStrategy.automatic)
                        }.pickerStyle(.radioGroup).labelsHidden().disabled(!runOptions.batch || !seedSupported)
                        Text(workspaceText(languageStore, "seedEffect")).workbenchSheetFont(WorkbenchDesign.Font.caption)
                        if !runOptions.batch || !seedSupported {
                            Text(dockText(!runOptions.batch ? "seedBatchOnly" : "seedUnsupported")).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button(dockText("close")) { runSettingsVisible = false }
                Spacer()
                Button(CommonText.reviewPlanAndRun.text(languageStore)) { if let target = validRunTarget { presentWorkspacePlan(target.id, mode: runRange) } }
                    .buttonStyle(WorkbenchPrimaryButtonStyle())
                    .disabled(validRunTarget == nil || !controller.canEditCanvas || !controller.bodyPath.isEmpty)
            }
        }.buttonStyle(WorkbenchGlassButtonStyle()).padding(WorkbenchDesign.Space.contentInset)
    }
    private var seedSupported: Bool {
        guard let target = validRunTarget, let draft = try? WorkflowWorkspaceRunDraft(controller: controller, target: target.id, mode: runRange) else { return false }
        return WorkflowBatchSeedSchedule.supportedNodeCount(in: draft.slice.plan, registry: controller.registry) > 0
    }
    private func isBatchRun(_ id: UUID) -> Bool { controller.batchStages.contains { $0.attempts.contains { $0.runID == id } } }
    var recordsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if recordsDetail { Button(dockText("backToRecords")) { recordsDetail = false } }
                else { Text(dockText("records")).font(.headline) }
                Spacer()
                Button(dockText("close"), systemImage: "xmark") { activityVisible = false }
                    .labelStyle(.iconOnly).help(dockText("close"))
            }
            ZStack {
                if visitedRecordsDetail || recordsDetail { retained(outputPanel.buttonStyle(WorkbenchGlassButtonStyle()).textFieldStyle(WorkbenchGlassTextFieldStyle()), visible: recordsDetail, id: "workflow-record-details-retained") }
                if !recordsDetail {
                    WorkbenchScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if controller.errorMessage != nil || controller.readOnlyReason != nil { statusStrip }
                            if controller.hasPendingSaves {
                                Button(dockText("saveRecord")) { Task { await controller.save() } }
                                    .disabled(controller.isRunning || controller.isSaving)
                            }
                            if !controller.batchStages.isEmpty {
                                WorkbenchActionRow(workspaceText(languageStore, "batches"), icon: "square.stack") {
                                    panelsState.output = .batches; recordsDetail = true
                                }
                            }
                            ForEach(controller.runs.reversed()) { run in
                                VStack(alignment: .leading, spacing: 5) {
                                    let selected = panelsState.runID == run.id
                                    let title = WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: languageStore)
                                    Button { inspectRun(run) } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(title).font(.subheadline).fontWeight(selected ? .semibold : nil)
                                            if let seconds = controller.batchStages.lazy.flatMap(\.attempts).first(where: { $0.runID == run.id })?.activeSeconds {
                                                Text(workspaceText(languageStore, "activeTime") + String(format: " %.2f s", seconds)).workbenchSheetFont(WorkbenchDesign.Font.caption)
                                            }
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                    }.buttonStyle(WorkbenchChromeButtonStyle(shape: .block, hoverOpacity: WorkbenchDesign.Ink.hover))
                                    HStack {
                                        if isBatchRun(run.id) {
                                            Button(workspaceText(languageStore, "batches")) { panelsState.selectRun(run.id); panelsState.output = .batches; recordsDetail = true }
                                        } else if run.id == controller.pendingPausedStopRunID {
                                            Button(CommonText.retrySaving.text(languageStore)) { Task { await controller.retryRunSaving(runID: run.id) } }
                                                .help(workspaceText(languageStore, "saveOnly.help"))
                                        } else if WorkflowCanvasPresentation.canResume(run.status) { recoveryActions(run) }
                                        Spacer(minLength: 0)
                                        Button(CommonText.showInProjectAssetLibrary.text(languageStore), systemImage: "tray.full") {
                                            revealLibrary(.init(controller: controller, source: .run(run.id), name: title))
                                        }.labelStyle(.iconOnly).help(CommonText.showInProjectAssetLibrary.text(languageStore))
                                    }
                                }.padding(8)
                                    .background(palette.ink(panelsState.runID == run.id ? WorkbenchDesign.Ink.listSelected : WorkbenchDesign.Ink.block),
                                                in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block))
                            }
                            if controller.runs.isEmpty { Text(dockText("noRecords")).foregroundStyle(.workbenchDetail) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }.padding(WorkbenchDesign.Space.contentInset).buttonStyle(WorkbenchGlassButtonStyle()).textFieldStyle(WorkbenchGlassTextFieldStyle())
            .onChange(of: recordsDetail, initial: true) { _, visible in
                if visible { visitedRecordsDetail = true } else { reviewTarget = nil }
            }
    }

    func cornerTools(targetWidth: CGFloat) -> some View {
        HStack(spacing: 8) {
            Button {
                canvasTool = canvasTool == .hand ? .pointer : .hand
            } label: {
                Image(systemName: "hand.draw").font(.system(size: WorkbenchDesign.Icon.largeAction))
                    .foregroundStyle(canvasTool == .hand ? palette.accentColor : palette.foregroundColor)
                    .frame(width: WorkbenchDesign.Workflow.handControl, height: WorkbenchDesign.Workflow.handControl)
            }.buttonStyle(WorkbenchChromeButtonStyle(shape: .circle)).workbenchPanel(in: WorkbenchControlShape.circle)
                .help(text("refinement.workflow.hand", "手形"))
                .disabled(viewportInteractionLocked).accessibilityLabel(text("refinement.workflow.hand", "手形"))
                .accessibilityAddTraits(canvasTool == .hand ? .isSelected : [])
                .accessibilityIdentifier("workflow-canvas-hand")
            WorkflowCanvasFitScope(camera: camera, targetWidth: targetWidth) { fitReady in
                WorkflowCanvasCameraScope(camera: camera, controller: controller, context: viewContext, changed: userChangedZoom) { zoom in
                    WorkflowCanvasCornerZoom(zoom: zoom, locked: viewportInteractionLocked, canFit: fitReady) {
                        fitAllNodes(targetWidth: targetWidth)
                    }
                }
            }
        }
    }

    @ViewBuilder func recoveryActions(_ run: WorkflowRun) -> some View {
        let waiting = WorkflowWorkspacePanels.records(in: run).filter { $0.step.status == .waiting }
        if WorkflowHumanPresentation.opensPendingDecision(run), run.planCheckpoint?.state != .paused, let first = waiting.first {
            Button(text("semantics.pending", "处理待确认内容")) { inspectPending(run, call: first) }
                .accessibilityIdentifier("workflow-open-pending-" + run.id.uuidString)
            if waiting.count > 1 {
                WorkbenchMenu(text("semantics.pending", "处理待确认内容")) {
                    WorkbenchMenuForEach(waiting) { call in
                        WorkbenchMenuAction(WorkflowHumanPresentation.name(call.step.node, in: WorkflowHumanPresentation.nodes(in: run), language: languageStore) + " · " + WorkflowHumanPresentation.call(call, in: WorkflowWorkspacePanels.records(in: run), language: languageStore)) {
                            inspectPending(run, call: call)
                        }
                    }
                } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel(text("semantics.pending", "处理待确认内容"))
            }
        } else if isBatchRun(run.id) {
            Button(workspaceText(languageStore, "batches")) { panelsState.selectRun(run.id); panelsState.output = .batches; recordsDetail = true }
        } else {
            WorkflowRunRecoveryButton(controller: controller, run: run, readOnly: isReadOnly || controller.isRunning)
            if run.planCheckpoint?.state == .paused {
                Button(dockText("stop")) { Task { await controller.stopPausedRun(runID: run.id) } }
                    .disabled(isReadOnly || controller.isRunning || controller.hasPendingSaves)
            }
        }
    }

    func inspectPending(_ run: WorkflowRun, call: WorkflowPlanCallRecord) {
        guard call.address.runID == run.id, let current = controller.runs.first(where: { $0.id == run.id }),
              current.status != .saving, current.planCheckpoint?.state != .paused,
              WorkflowWorkspacePanels.records(in: current).contains(where: {
                  $0.id == call.id && $0.address == call.address && $0.step.node.id == call.step.node.id && $0.step.status == .waiting
              }) else { return }
        let target = WorkflowCallReference(address: call.address, stepID: call.id)
        panelsState.selectRun(run.id)
        panelsState.selectResult(node: call.step.node.id, call: target)
        reviewTarget = target
        recordsDetail = true; activityVisible = true; workspaceDraft = nil; runSettingsVisible = false
    }

    @ViewBuilder
    private var statusStrip: some View {
        HStack(spacing: 10) {
            if let reason = controller.readOnlyReason {
                Label(workflowText(languageStore, controller.readOnlyCode ?? "workflow.stepStatus.failed", arguments: controller.readOnlyArguments ?? [:]), systemImage: "lock.fill")
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("workflow-read-only")
            }
            if controller.isSaving {
                ProgressView().controlSize(.small)
                Text(workflowText(languageStore, "workflow.status.savingNow"))
            } else if runningHere {
                ProgressView().controlSize(.small)
                Text(runningSummary(fallback: workflowText(languageStore, "workflow.status.runningNow")))
                    .help(controller.progressPresentation?.showsLowMemory == true ? workflowText(languageStore, "memory.runningHelp") : "")
            } else if controller.progressPresentation?.code == "runSaved" {
                Text(WorkflowDockRecovery.summary(currentDockRun, language: languageStore)).foregroundStyle(.workbenchDetail)
            } else if !controller.isRunning && (!controller.progressMessage.isEmpty || controller.progressPresentation != nil) {
                Text(controller.progressPresentation.map { workflowProgressText($0, language: languageStore) } ?? workflowRecoveryProgressText(controller.progressMessage, language: languageStore)).foregroundStyle(.workbenchDetail)
            }
            Spacer()
            if let rawError = controller.errorMessage {
                let error = controller.errorCode.map { workflowText(languageStore, $0, fallback: rawError, arguments: controller.errorArguments ?? [:]) }
                    ?? workflowRecoveryErrorText(rawError, runs: controller.runs, language: languageStore)
                VStack(alignment: .leading, spacing: 4) {
                    let diagnostic = VideoImportDiagnostic(controller.errorCode, controller.errorArguments ?? [:])
                    Label(error, systemImage: "exclamationmark.triangle.fill").lineLimit(diagnostic == nil ? 2 : nil)
                    if let video = diagnostic {
                        video.technicalInformation(languageStore)
                    } else if controller.errorCode != nil {
                        DisclosureGroup(consistencyText(languageStore, "error.original")) {
                            Text(controller.errorCode ?? "").textSelection(.enabled)
                            ForEach((controller.errorArguments ?? [:]).keys.sorted(), id: \.self) { name in
                                Text(name + ": " + (controller.errorArguments?[name] ?? "")).textSelection(.enabled)
                            }
                        }
                    }
                    if let saveCode = controller.saveErrorCode {
                        WorkbenchIssueText(raw: "", key: saveCode, arguments: controller.saveErrorArguments ?? [:])
                    }
                }.foregroundStyle(.red).help(error).accessibilityIdentifier("workflow-error")
                Button(CommonText.closePanel.text(languageStore),
                       systemImage: "xmark") { controller.errorMessage = nil }
                    .labelStyle(.iconOnly)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(minHeight: 34)

    }

    var viewContext: WorkflowCanvasViewContext {
        WorkflowCanvasViewContext(projectID: controller.projectID, rootGraphID: controller.rootGraph?.id,
            bodyPath: controller.bodyPath.map(WorkflowCanvasBodyLocation.init), instanceID: controller.projectInstanceID)
    }

    func rememberViewContext() {
        guard camera.owner == ObjectIdentifier(controller), camera.context == viewContext,
              camera.restoredOwner == ObjectIdentifier(controller), camera.restoringCenter == nil else { return }
        viewStates.capture(zoom: camera.zoom, rawVisibleCenter: camera.visibleCenter,
            selectedNodeID: controller.selectedNodeID, for: viewContext)
    }

    var libraryInsertionPoint: () -> CGPoint? {
        let context = viewContext
        let camera = camera
        let controller = controller
        return {
            let current = WorkflowCanvasViewContext(projectID: controller.projectID,
                rootGraphID: controller.rootGraph?.id,
                bodyPath: controller.bodyPath.map(WorkflowCanvasBodyLocation.init), instanceID: controller.projectInstanceID)
            guard camera.owner == ObjectIdentifier(controller), camera.context == context,
                  current == context else { return nil }
            return camera.insertionPoint
        }
    }

    func fitNewGraphIfMeasured() {
        guard let pending = camera.pendingFirstFit, pending == viewContext,
              let width = camera.viewport?.surfaceWidth, let graph = controller.graph,
              graph.nodes.allSatisfy({ measuredCardSizes[$0.id] != nil }) else { return }
        fitAllNodes(targetWidth: width, initial: true)
    }

    func fitAllNodes(targetWidth: CGFloat, initial: Bool = false) {
        guard camera.owner == ObjectIdentifier(controller),
              !viewportInteractionLocked, camera.context == viewContext,
              let canvasViewport = camera.viewport, canvasViewport.permitsFit(targetWidth: targetWidth), let graph = controller.graph,
              !graph.nodes.isEmpty else { return }
        let geometry = WorkflowGraphGeometry(graph: graph, tools: controller.tools,
                                             registry: controller.registry)
        let bounds = WorkflowCanvasFit.bounds(geometry: geometry, sizes: measuredCardSizes)
        let width = canvasViewport.surfaceWidth + 2 * Self.canvasInset
        let shell = WorkbenchShellLayout(viewport: .init(width: width, height: canvasViewport.clip.height),
            navigationTop: navigationTop, modeWidth: navigationModeWidth,
            requested: sidebars.requestedWidths(at: width), leading: showInspector, trailing: showLibrary)
        var visible = shell.center.offsetBy(dx: -Self.canvasInset, dy: 0)
        visible.size.height -= WorkbenchDesign.Height.runDock + WorkbenchDesign.Space.edge
        guard let fitted = WorkflowCanvasFit.view(for: bounds, clip: canvasViewport.clip, visible: visible, margin: initial ? 24 : 28) else { return }
        camera.pendingFirstFit = nil
        let (zoom, center) = fitted
        camera.restoringCenter = center
        camera.zoom = zoom
        camera.visibleCenter = center
        rememberViewContext()
        navigationRequest = WorkflowCanvasNavigationRequest(rawCenter: center)
    }

    func restoreInitialViewContext() {
        camera.owner = ObjectIdentifier(controller)
        // ProjectSession publishes the controller before its asynchronous load.
        // Do not consume the one-time restoration while that host is still empty.
        guard controller.projectID != nil, controller.projectInstanceID != nil,
              controller.rootGraph != nil else { return }
        if camera.restoredOwner != ObjectIdentifier(controller),
           let last = viewStates.lastContext(projectID: controller.projectID, instanceID: controller.projectInstanceID),
           let root = controller.graphs.first(where: { $0.id == last.rootGraphID }) {
            controller.selectedGraphID = root.id
            let path = last.bodyPath.map { WorkflowBodyLocation(nodeID: $0.nodeID, slot: $0.slot) }
            // A removed body is not another body with the same label. Fall back
            // to this root without showing a stale navigation error or editing it.
            let destination = (try? WorkflowGraphEditing.body(in: root, path: path)) != nil ? path : []
            if controller.bodyPath != destination {
                // A retained controller may already be inside this root when a
                // new host mounts. Never append the saved full path to that path.
                for _ in controller.bodyPath { controller.closeBody() }
                if controller.bodyPath.isEmpty {
                    for location in destination { controller.openBody(nodeID: location.nodeID, slot: location.slot) }
                }
            }
        }
        let firstOpen = camera.restoredOwner != ObjectIdentifier(controller)
        camera.restoredOwner = ObjectIdentifier(controller)
        restoreViewContext(viewContext, firstOpen: firstOpen)
    }

    func restoreViewContext(_ context: WorkflowCanvasViewContext, firstOpen: Bool = false) {
        camera.context = nil
        camera.pendingFirstFit = nil
        camera.restoringCenter = nil
        runTarget = nil
        if let saved = viewStates.state(for: context) {
            if let id = saved.runTargetID, controller.graph?.nodes.contains(where: { $0.id == id }) == true {
                runTarget = .init(context: runContext, nodeID: id)
            } else if saved.runTargetID != nil { viewStates.rememberTarget(nil, for: context) }
            camera.zoom = WorkflowCanvasLayoutPolicy.restoredZoom(saved.zoom)
            camera.visibleCenter = saved.rawVisibleCenter
            camera.restoringCenter = saved.rawVisibleCenter
            navigationRequest = WorkflowCanvasNavigationRequest(rawCenter: saved.rawVisibleCenter)
            controller.selectedNodeID = controller.graph?.nodes.contains(where: { $0.id == saved.selectedNodeID }) == true
                ? saved.selectedNodeID : nil
        } else {
            camera.zoom = 1
            if let graph = controller.graph {
                if !graph.nodes.isEmpty { camera.pendingFirstFit = context }
                let geometry = WorkflowGraphGeometry(graph: graph, tools: controller.tools,
                    registry: controller.registry)
                camera.visibleCenter = CGPoint(
                    x: geometry.size.width / 2 - geometry.translation.width,
                    y: geometry.size.height / 2 - geometry.translation.height)
            }
            navigationRequest = WorkflowCanvasNavigationRequest(rawCenter: nil)
        }
        camera.insertionPoint = camera.visibleCenter
        camera.context = context
        if firstOpen, controller.graph?.nodes.isEmpty == false { camera.pendingFirstFit = context }
        fitNewGraphIfMeasured()
        // A graph switch can complete without any scrolling or selection event.
        // Preserve the saved zoom and center while navigation settles.
        if camera.restoredOwner == ObjectIdentifier(controller), context == viewContext,
           let graph = controller.graph {
            viewStates.activate(context, initial: .init(zoom: camera.zoom,
                rawVisibleCenter: camera.visibleCenter,
                selectedNodeID: graph.nodes.first { $0.id == controller.selectedNodeID }?.id))
        }
    }

    var isReadOnly: Bool {
        !WorkflowCanvasPresentation.allowsMutation(readOnlyReason: controller.readOnlyReason)
    }

    func guarded(_ callback: @escaping () -> Void) -> () -> Void {
        { guard !isReadOnly else { return }; callback() }
    }

    func presentPlan(nodeID: UUID, only: Bool) {
        setRunTarget(nodeID);runRange=only ? 1:0;presentWorkspacePlan(nodeID,mode:runRange)
    }
    var currentPlanMarks:[UUID:WorkflowPlanMark] {
        guard let draft=workspaceDraft,draft.isCurrent(in:controller) else { return [:] }
        return draft.marks(batch: runOptions.batch).mapValues { $0 }.reduce(into:[:]) { result,item in
            var mark=item.value;mark.historicalLabel=planInputLabels[item.key];result[item.key]=mark
        }
    }
    func presentWorkspacePlan(_ node:UUID,mode:Int) {
        guard !isReadOnly else { return }
        do {
            // Opening a plan is an explicit action. A retained host can switch
            // projects without delivering another appearance callback.
            let draft = try WorkflowWorkspaceRunDraft(controller: controller, target: node, mode: mode)
            let batch = runOptions.batch
            planInputLabels = [:]
            workspaceDraft = draft
            activityVisible = false
            runSettingsVisible = false
            Task { @MainActor in
                guard workspaceDraft?.id == draft.id, draft.isCurrent(in: controller) else { return }
                if let session = viewerModel?.projectSession, session.workflow === controller {
                    await session.recheckWorkflowDestination()
                    guard workspaceDraft?.id == draft.id, draft.isCurrent(in: controller) else { return }
                }
                let issue = await controller.previewIssue(in: draft.slice, allowReuse: mode == 0 && !batch)
                guard workspaceDraft?.id == draft.id, draft.isCurrent(in: controller), batch == runOptions.batch else { return }
                workspaceDraft?.blocker = issue
                workspaceDraft?.checkedBatch = batch
            }
        }
        catch { controller.reportIssue(error as? DIssue ?? DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")); workspaceDraft=nil; activityVisible=true; recordsDetail=false; runSettingsVisible=false }
    }
    func openValue(_ value:WorkflowValue,_ call:WorkflowCallReference,_ title:String, port: String? = nil, side: WorkflowViewerValueSide = .output) {
        guard let viewerModel,viewerModel.projectSession.workflow === controller else { return }
        do { try viewerModel.viewers.open(.init(title:title,subtitle:controller.runs.first { $0.id == call.address.runID }.map { WorkflowHumanPresentation.run($0,in:controller.runs,stages:controller.batchStages,language:languageStore) } ?? "",value:value,call:call,port:port,side:side,usesCallTitle: true),model:viewerModel,language:languageStore) }
        catch { controller.reportIssue(error as? DIssue ?? DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
    }
    func openCall(_ run:WorkflowRun,record:WorkflowPlanCallRecord) {
        let port=record.step.outputs.keys.sorted().first
        let value=port.flatMap { record.step.outputs[$0] } ?? record.step.humanTask.map { WorkflowValue.data($0.materials) } ?? .data(.text(""))
        openValue(value,.init(address:record.address,stepID:record.id),WorkflowHumanPresentation.name(record.step.node,in:WorkflowHumanPresentation.nodes(in:run),language:languageStore), port: port, side: port == nil ? .materials : .output)
    }
}
