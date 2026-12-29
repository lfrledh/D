import AppKit
import DWorkbench
import SwiftUI
import UniformTypeIdentifiers

/// Native location choices; model and project ownership remain with ProjectSession.
struct WorkflowHostView: View {
    let model: WorkbenchModel
    let nodeTags: ModelNodeTagStore
    var metadata: SharedLibraryStore? = nil
    var library: ModelLibraryModel? = nil
    var onQuickUse: ((WorkflowNode) -> Void)? = nil
    var libraryContent: ((WorkflowCanvasLibraryMode, @escaping () -> CGPoint?, @escaping () -> Void) -> AnyView)? = nil
    var libraryHeaderContent: ((WorkflowCanvasLibraryMode) -> AnyView)? = nil
    var onExpandLibrary: ((WorkflowCanvasLibraryMode, WorkflowLibraryContext?, @escaping () -> Void, WorkflowContainerNavigation) -> Void)? = nil
    var onImportLibraryAsset: (() -> Void)? = nil
    var onSharedAssetDrop: ((UUID, UUID?, UUID, CGPoint, WorkflowCanvasInsertionTarget) -> Bool)? = nil
    var acceptsLegacyAsset: ((UUID, UUID) -> Bool)? = nil
    @Environment(\.dLanguageStore) private var languageStore
    var body: some View {
        let owner = model.projectSession
        let openingID = owner.workflowOpeningID
        Group {
            if let controller = owner.workflow {
                WorkflowCanvasView(controller: controller,
                    onTextModel: { chooseModel(controller: controller, kind: .text) },
                    onImageModel: { chooseModel(controller: controller, kind: .image) },
                    onImport: { id in Task { await importFile(nodeID: id, controller: controller) } },
                    onDestination: { Task { await destination(controller) } },
                    onPublishText: {
                        let owner = model.projectSession
                        guard let target = controller.canvasInsertionTarget(), let source = owner.text,
                              !model.isChangingProject else { return }
                        let documentID = source.editor.document.id, epoch = owner.navigationEpoch
                        Task {
                            guard model.projectSession === owner, owner.workflow === controller, owner.text === source,
                                  source.editor.document.id == documentID, owner.navigationEpoch == epoch else { return }
                            await owner.publishTextToWorkflow(target: target, controller: controller)
                        }
                    },
                    onReturnText: { ref in Task { await model.projectSession.returnWorkflowText(ref) } },
                    onAdditionalModel: { chooseModel(controller: controller, kind: $0) },
                    onManageModels: { [weak controller] in
                        guard let controller, owner.workflow === controller, model.projectSession === owner else { return }
                        library?.presentManagement()
                    },
                    onNestedModel: { chooseNestedModel(controller: controller, item: $0) },
                    onRecord: { nodeID in Task { await model.projectSession.startWorkflowRecording(nodeID: nodeID, controller: controller) } },
                    nodeTags: nodeTags, metadata: metadata,
                    onImportAsset: onImportLibraryAsset ?? { Task { await importAsset(controller) } },
                    onDropFile: { url in
                        guard model.projectSession.workflow === controller, controller.canEditCanvas else { return false }
                        await importAssetURL(url, controller: controller); return true
                    }, onDropCanvasFile: { url, point in
                        guard model.projectSession.workflow === controller, !model.isChangingProject,
                              let owner = controller.assetLibraryOwner, let target = controller.canvasInsertionTarget() else { return false }
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        do {
                            let inserted = try await controller.importCanvasFile(url, owner: owner, target: target, x: point.x, y: point.y)
                            if !inserted { controller.reportIssue(.init("The asset was saved but the target changed before insertion.", code: "container.importedTargetChanged")) }
                        } catch { controller.reportIssue(.init(presenting: error, fallbackCode: UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true ? "viewer.imageUnreadable" : "container.issue.actionFailed")) }
                        return true
                    }, onQuickUse: onQuickUse, libraryContent: libraryContent, libraryHeaderContent: libraryHeaderContent, libraryProjectName: model.manifest?.name ?? "",
                    onSharedAssetDrop: onSharedAssetDrop, acceptsLegacyAsset: acceptsLegacyAsset, captureControls:AnyView(captureControls),
                    publishDocumentDescription: model.projectSession.text != nil && !model.isChangingProject ? layoutText(languageStore, "documentHelp", arguments: ["source": model.manifest?.documents.first(where: { $0.id == model.projectSession.text?.editor.document.id })?.name ?? "—", "target": controller.graph?.name ?? model.manifest?.name ?? "—"]) : nil,
                    destinationEnabled: !model.isBusy && !model.isChangingProject && controller.readOnlyReason == nil)
                    .rememberingCanvas(in: model.workflowCanvasViews)
                    .expandingLibrary(onExpandLibrary)
                    .environment(\.workflowViewerModel,model)
                    .environment(\.workflowContainerLibrary,metadata)
                    .task(id: "collection:\(controller.collectionRequests.last?.id ?? "none"):\(controller.collectionDrainReady)") {
                        await controller.processCollectionRequests { request in
                            guard request.folderID != nil || request.tagIDs?.isEmpty == false else { return }
                            guard let metadata, model.projectSession.workflow === controller, controller.assetLibraryOwner == request.owner else { throw SharedLibraryError.staleAnnotation }
                            try metadata.applyCollectionOrganization(request, runs: controller.runs)
                        }
                    }
                    .environment(\.workflowPrepareNode, preparationAction(controller: controller))
                    .environment(\.workflowPreparingModels, library?.preparingNodeIdentities ?? [])
                    .environment(\.workflowModelPreparation, library?.nodePreparationPresentation)
                    .environment(\.workflowModelInstallations, installations)
                    #if DEBUG
                    .background {
                        if let request = owner.finderFrameRequest {
                            FinderCanvasDrawMarker {
                                owner.recordFinderCanvasDraw(request: request, opening: openingID)
                            }.id(request).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    #endif
                    .onAppear { model.viewers.library=metadata }
                    .onChange(of:controller.mediaPreviewReference) { _,reference in
                        guard let reference,model.projectSession.workflow === controller else { return }
                        controller.mediaPreviewReference=nil
                        do { try model.viewers.open(.init(title:controller.availableAssets.first { $0.id == reference.assetID }?.name ?? WorkbenchBuildInfo.displayName,subtitle:model.manifest?.name ?? "",value:.asset(reference)),model:model,language:languageStore) }
                        catch { controller.reportIssue(error as? DIssue ?? DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
                    }

            } else if owner.isOpeningWorkflow {
                ProgressView(workflowText(languageStore, "workflow.host.loading", fallback: "正在读取项目工作流…"))
                    .accessibilityIdentifier("workflow-open-loading")
            } else {
                VStack(spacing: WorkbenchDesign.Space.compactInset) {
                    Text(workflowText(languageStore, "workflow.host.openFailed", fallback: "未能打开这个项目的工作流。"))
                        .accessibilityIdentifier("workflow-open-failure")
                    Button(workflowText(languageStore, "workflow.host.retry", fallback: "重试")) {
                        Task { await owner.retryWorkflowOpen(for: openingID) }
                    }
                    .disabled(owner.isChangingProject)
                    .accessibilityIdentifier("workflow-open-retry")
                    if let issue = owner.workflowOpenIssue {
                        DisclosureGroup(consistencyText(languageStore, "error.original")) {
                            Text(issue.reason).textSelection(.enabled)
                            if let code = issue.code {
                                Text(code).textSelection(.enabled)
                            }
                            ForEach((issue.arguments ?? [:]).keys.sorted(), id: \.self) { name in
                                Text(name + ": " + (issue.arguments?[name] ?? "")).textSelection(.enabled)
                            }
                        }
                        .accessibilityIdentifier("workflow-open-diagnostic")
                    }
                }
                .padding(WorkbenchDesign.Space.block)
            }
        }
        .environment(\.workbenchModelReadiness, owner.explicitModelReadiness)
        .background {
            WorkflowPresentation(owner: owner, openingID: owner.isChangingProject ? nil : openingID)
                .accessibilityHidden(true)
        }
    }

    /// The retained pane receives native updates even when SwiftUI appearance tasks do not run.
    private struct WorkflowPresentation: NSViewRepresentable {
        let owner: ProjectSession
        let openingID: UUID?

        final class PresentationView: NSView {
            weak var owner: ProjectSession?
            var openingID: UUID?
            private var queued = false

            func requestPresentation() {
                guard !queued, openingID != nil else { return }
                queued = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    queued = false
                    // Read the latest host update after SwiftUI has finished its transaction.
                    guard window != nil, !isHiddenOrHasHiddenAncestor, let owner, let openingID else { return }
                    owner.presentWorkflow(for: openingID)
                }
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                requestPresentation()
            }

            override func viewDidUnhide() {
                super.viewDidUnhide()
                requestPresentation()
            }

            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }

        func makeNSView(context: Context) -> PresentationView { PresentationView() }

        func updateNSView(_ view: PresentationView, context: Context) {
            guard view.owner !== owner || view.openingID != openingID else { return }
            view.owner = owner
            view.openingID = openingID
            view.requestPresentation()
        }

        static func dismantleNSView(_ view: PresentationView, coordinator: ()) {
            view.openingID = nil
            view.owner = nil
        }
    }

    private var installations: [String: ModelID] {
        Dictionary(model.projectSession.explicitModelChoices.compactMap { choice in
            model.projectSession.workflowInstallationID(for: choice.id).map { (choice.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }
    private var captureControls:some View {
        VStack(spacing: WorkbenchDesign.Space.compactInset) {
            WorkflowCaptureRecoveryView(model: model)
            if model.projectSession.workflowRecordingNodeID != nil {
                HStack(spacing: WorkbenchDesign.Space.compactInset) {
                    Text(languageStore?.text("workflow.recording.active", fallback: "本次原声录音：结束后保存为独立资产。") ?? "本次原声录音")
                        .font(.system(size: WorkbenchDesign.Font.caption)).padding(.leading, WorkbenchDesign.Space.block)
                    Button {
                        Task { await model.projectSession.finishWorkflowRecording() }
                    } label: {
                        Text(languageStore?.text("workflow.recording.finish", fallback: "结束录音／取消许可等待") ?? "结束录音")
                            .padding(.horizontal, WorkbenchDesign.Space.contentInset).frame(minHeight: WorkbenchDesign.Height.control)
                    }.buttonStyle(WorkbenchChromeButtonStyle(shape: .capsule, hoverOpacity: WorkbenchDesign.Ink.hover))
                        .accessibilityIdentifier("workflow-record-finish")
                }.padding(WorkbenchDesign.Space.compactInset).frame(minHeight: WorkbenchDesign.Height.bar).workbenchPanel(in: Capsule())
            }
        }
    }
    private func preparationAction(controller: WorkflowController) -> (@MainActor (UUID) -> Void)? {
        guard library != nil else { return nil }
        return { id in prepareNode(id, controller: controller) }
    }
    private func prepareNode(_ nodeID: UUID, controller: WorkflowController) {
        guard let library, let graph = controller.graph,
              let node = graph.nodes.first(where: { $0.id == nodeID }),
              let identity = node.parameters["modelID"]?.string,
              let choice = WorkflowModelRoutes.draftChoice(operationID: node.operationID, modelID: identity),
              let target = controller.modelSelectionTarget(nodeID: nodeID) else { return }
        let owner = model.projectSession, store = model.projectSession.currentStore
        let rootID = controller.rootGraph?.id, path = controller.bodyPath
        let isCurrent: @MainActor () -> Bool = {
            guard (try? owner.checkWorkflowModelSelection(target: target, controller: controller)) != nil else { return false }
            return model.projectSession === owner && owner.currentStore === store && owner.workflow === controller
                && !owner.isChangingProject && controller.canEditCanvas
                && controller.rootGraph?.id == rootID && controller.bodyPath == path && controller.graph?.id == graph.id
                && controller.graph?.nodes.contains(where: {
                    $0.id == nodeID && $0.operationID == node.operationID && $0.parameters["modelID"]?.string == identity
                }) == true
        }
        Task {
            await library.requestNodeAcquisition(operationID: node.operationID, identity: identity, title: node.title, isCurrent: isCurrent) { id, stillAuthorized in
                guard stillAuthorized(), isCurrent() else { throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                _ = try await owner.selectWorkflowInstallation(id: id) { prepared in
                    guard stillAuthorized(), isCurrent(), prepared.id == identity, prepared.kind == choice.kind else {
                        throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged")
                    }
                }
                // modelID was already frozen in the draft. Do not edit the graph,
                // fork a running original, add Undo, or select any Quick draft.
            }
            library.isPresented = true
        }
    }
    /// Nested tool definitions are immutable. Resolve a named installation for
    /// a pin, or an explicit project preference for this operation, never edit
    /// the parent node or launch a run on return.
    private func chooseNestedModel(controller: WorkflowController, item: WorkflowController.ScopedSelection) {
        let owner = model.projectSession
        let tools = controller.tools
        guard let library, let store = owner.currentStore, let root = controller.rootGraph,
              !item.path.isEmpty, owner.workflow === controller, root.id == item.rootID,
              controller.projectInstanceID == item.instanceID,
              let kind = controller.registry.operation(item.operationID)?.definition.modelKind else { return }
        let token = UUID()
        let pinned = item.resolution.source == .manual ? item.resolution.identity : nil
        let previous = owner.workflowModelPreference(operation: item.operationID)
        let current: @MainActor () -> Bool = {
            library.ownsSelection(token) && model.projectSession === owner && owner.currentStore === store &&
            owner.workflow === controller && !owner.isChangingProject && controller.canEditCanvas &&
            controller.rootGraph == root && controller.tools == tools && controller.bodyPath.isEmpty &&
            owner.workflowModelPreference(operation: item.operationID) == previous
        }
        library.presentSelection(generation: token, identity: pinned, allowsReselectingCurrent: true) { id in
            do {
                guard current() else { throw CancellationError() }
                let choice = try await owner.selectWorkflowInstallation(id: id) { choice in
                    guard current() else { throw CancellationError() }
                    guard choice.kind == kind, pinned == nil || choice.id == pinned,
                          WorkflowModelRoutes.permitsSelection(operationID: item.operationID, modelID: choice.id) else {
                        throw DIssue("Incompatible model", code: "workflow.issue.modelCapabilityMismatch")
                    }
                }
                guard current() else { return }
                if pinned == nil, choice.id != previous {
                    guard await owner.preferWorkflowModel(choice.id, operation: item.operationID, isCurrent: current) else {
                        throw DIssue("Model selection changed", code: "modelManagement.targetChanged")
                    }
                }
                if library.ownsSelection(token) { library.isPresented = false }
            } catch is CancellationError { } catch {
                if library.ownsSelection(token) { library.report(error, context: "Model selection") }
            }
        }
        library.captureSelectionPresentation(workflowText(languageStore,
            pinned == nil ? "workflow.start.choosePreferred" : "quick.action.chooseModel"), isCurrent: current)
    }
    private func chooseModel(controller: WorkflowController, kind: WorkflowModelKind) {
        // Capture synchronously, before either the task or the native panel suspends.
        guard let target = controller.modelSelectionTarget(), target.kind == kind,
              controller.canChooseInstallation(target) else { return }
        let pinned = target.canChangeModel ? nil : target.previousIdentity
        if let library {
            let owner = model.projectSession
            let token = UUID()
            library.presentSelection(generation: token, identity: pinned, allowsReselectingCurrent: pinned != nil) { id in
                do {
                    guard model.projectSession === owner else { throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                    try owner.checkWorkflowModelSelection(target: target, controller: controller)
                    let choice = try await owner.selectWorkflowInstallation(id: id) { choice in
                        guard library.ownsSelection(token), controller.canChooseInstallation(target) else { throw CancellationError() }
                        guard model.projectSession === owner else { throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                        try owner.checkWorkflowModelSelection(target: target, controller: controller)
                        try target.validateSelection(choice.id)
                        guard choice.kind == kind else { throw DIssue(library.managementText("wrongKind", "此模型与目标节点类型不符。"), code: "modelManagement.wrongKind") }
                    }
                    guard library.ownsSelection(token), model.projectSession === owner,
                          controller.canChooseInstallation(target) else { return }
                    try owner.checkWorkflowModelSelection(target: target, controller: controller)
                    guard choice.kind == kind else { throw DIssue(library.managementText("wrongKind", "此模型与目标节点类型不符。"), code: "modelManagement.wrongKind") }
                    controller.bindModel(choice.id, to: target)
                    library.isPresented = false
                } catch is CancellationError { } catch {
                    if library.ownsSelection(token) { library.report(error, context: "Model selection") }
                }
            }
            let targetName = controller.graph?.nodes.first { $0.id == target.nodeID }.map { WorkflowHumanPresentation.name($0, in: controller.graph?.nodes ?? []) } ?? library.managementText("unknown", "未知")
            let targetTitle = (model.manifest?.name ?? WorkbenchBuildInfo.displayName) + " · " + ([controller.rootGraph?.name, controller.bodyPath.isEmpty ? nil : controller.graph?.name].compactMap { $0 }.joined(separator: " / ")) + " · " + targetName
            library.captureSelectionPresentation(targetTitle) {
                guard model.projectSession === owner, controller.canChooseInstallation(target) else { return false }
                do { try owner.checkWorkflowModelSelection(target: target, controller: controller); return true } catch { return false }
            }
            if pinned != nil { return }
            library.configurationSelectionAction = { item in
                guard library.ownsSelection(token) else { return }
                do {
                    guard model.projectSession === owner,
                          item.selectable, try owner.modelInventoryConfigurations().contains(item),
                          item.identity.hasPrefix(kind.rawValue + ":") else { throw DIssue(library.managementText("targetChanged", "选用目标或配置已改变，资源保留。"), code: "modelManagement.targetChanged") }
                    try owner.checkWorkflowModelSelection(target: target, controller: controller)
                    try target.validateSelection(item.identity)
                    controller.bindModel(item.identity, to: target)
                    library.isPresented = false
                } catch { library.report(error, context: "Model selection") }
            }
            return
        }
        guard pinned == nil else { return }
        Task {
            if kind == .pitch {
                guard model.projectSession.workflow === controller, controller.isCurrent(target) else { return }
                model.projectSession.bindSelectedWorkflowModel(); return
            }
            do {
                try model.projectSession.checkWorkflowModelRegistration(target: target, controller: controller)
                let panel = NSOpenPanel(); panel.title = (languageStore?.text("workflow.host.model", fallback: "选择此节点使用的已安装模型") ?? "选择此节点使用的已安装模型")
                panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
                guard await panel.begin() == .OK, let url = panel.url else { return }
                try model.projectSession.checkWorkflowModelRegistration(target: target, controller: controller)
                await model.projectSession.registerWorkflowModel(at: url, target: target, controller: controller)
            } catch { controller.reportIssue(.init(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
        }
    }
    private func importFile(nodeID: UUID, controller: WorkflowController) async {
        guard !model.isChangingProject else { return }
        guard let target = controller.assetBindingTarget(nodeID: nodeID),
              let (url, mode) = await NativeAssetImportPanel.choose(language: languageStore),
              model.projectSession.workflow === controller, controller.isCurrent(target) else { return }
        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        await controller.importFile(url, nodeID: nodeID, mode: mode)
    }
    private func importAsset(_ controller: WorkflowController) async {
        guard controller.canEditCanvas, !model.isChangingProject else { return }
        guard let (url, mode) = await NativeAssetImportPanel.choose(language: languageStore) else { return }
        await importAssetURL(url, controller: controller, mode: mode)
    }
    private func importAssetURL(_ url: URL, controller: WorkflowController, mode: AssetImportMode = .copy) async {
        guard model.projectSession.workflow === controller, controller.canEditCanvas, !model.isChangingProject else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        await controller.importLibraryFile(url, mode: mode)
    }
    private func destination(_ controller: WorkflowController) async {
        await Self.chooseDestination(controller, model: model, language: languageStore)
    }
    static func chooseDestination(_ controller: WorkflowController, model: WorkbenchModel, language languageStore: UILanguageStore?) async {
        guard model.projectSession.workflow === controller, controller.readOnlyReason == nil, !model.isBusy, !model.isChangingProject else { return }
        let session = model.projectSession
        await session.recheckWorkflowDestination()
        guard !Task.isCancelled, session.workflow === controller, controller.readOnlyReason == nil,
              !model.isBusy, !model.isChangingProject else { return }
        let version = controller.destinationVersion
        let saved: String?
        switch session.exportLocation {
        case .unset: saved = nil
        case .remembered(let name): saved = name
        case .invalid(let name): saved = name
        }
        if let saved {
            let alert = NSAlert()
            let key: String
            if case .invalid = session.exportLocation { key = "workflow.export.invalid" }
            else { key = "workflow.export.remembered" }
            alert.messageText = workflowText(languageStore, key, arguments: ["name": saved])
            if session.exportAccess.activeIsTemporary {
                if let name = session.exportAccess.activeName {
                    alert.informativeText = workflowText(languageStore, "workflow.export.once", arguments: ["name": name])
                } else if session.exportAccess.activeInvalidReason != nil {
                    alert.informativeText = workflowText(languageStore, "workflow.export.onceInvalid")
                }
            }
            alert.addButton(withTitle: workflowText(languageStore, "workflow.export.change"))
            alert.addButton(withTitle: workflowText(languageStore, "workflow.export.forget"))
            alert.addButton(withTitle: workflowText(languageStore, "common.action.cancelPanel"))
            let response = await WorkbenchConfirmation.present(alert, owner: NSApp.keyWindow ?? NSApp.mainWindow,
                                                              cancelResponse: .alertThirdButtonReturn)
            guard session.workflow === controller, version == controller.destinationVersion else { return }
            if response == .alertSecondButtonReturn {
                if !(await session.forgetWorkflowDestination()), session.workflow === controller, let message = session.errorMessage {
                    controller.reportIssue(.init(message, code: session.errorCode, arguments: session.errorArguments))
                }
                return
            }
            guard response == .alertFirstButtonReturn else { return }
        }
        let remember = NSButton(checkboxWithTitle: workflowText(languageStore, "workflow.export.remember"), target: nil, action: nil)
        remember.focusRingType = .none
        remember.sizeToFit()
        let panel = NSOpenPanel(); panel.title = (languageStore?.text("workflow.host.destination", fallback: "选择导出目录（新建包含媒体、配方和回执的导出包）") ?? "选择导出目录（新建包含媒体、配方和回执的导出包）")
        if saved == nil, session.exportAccess.activeIsTemporary {
            if let name = session.exportAccess.activeName {
                panel.message = workflowText(languageStore, "workflow.export.once", arguments: ["name": name])
            } else if session.exportAccess.activeInvalidReason != nil {
                panel.message = workflowText(languageStore, "workflow.export.onceInvalid")
            }
        }
        panel.accessoryView = remember
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        guard await panel.begin() == .OK, let url = panel.url, model.projectSession.workflow === controller, controller.readOnlyReason == nil, !model.isBusy, !model.isChangingProject else { return }
        guard version == controller.destinationVersion else { return }
        await session.selectWorkflowDestination(at: url, remember: remember.state == .on)
    }
}

/// Recovery must be reachable without navigating to the audio page: a failed
/// capture deliberately blocks that navigation until the user preserves it.
struct WorkflowCaptureRecoveryView: View {
    let model: WorkbenchModel
    @Environment(\.dLanguageStore) private var languageStore
    var body: some View {
        if let audio = model.projectSession.audio, !audio.pendingCaptures.isEmpty {
            let contextID = audio.contextID
            let documentID = model.activeDocumentID
            VStack(alignment: .leading, spacing: 8) {
                Text(languageStore?.text("workflow.recording.recovery", fallback: "待恢复录音：重试保存，或保留原文件后继续。") ?? "待恢复录音")
                ForEach(audio.pendingCaptures) { capture in
                    HStack {
                        Text(capture.name).lineLimit(1).help(capture.name)
                        Button(languageStore?.text("workflow.recording.retry", fallback: "重试保存") ?? "重试保存") {
                            Task { await model.retryPendingAudioCapture(id: capture.id,
                                contextID: contextID, renderDocumentID: documentID) }
                        }.accessibilityIdentifier("workflow-record-retry-\(capture.id.uuidString)")
                        Button(languageStore?.text("workflow.recording.keep", fallback: "保留待恢复，继续操作") ?? "保留待恢复，继续操作") {
                            model.keepPendingAudioCaptureForRecovery(id: capture.id,
                                contextID: contextID, renderDocumentID: documentID)
                        }.accessibilityIdentifier("workflow-record-keep-\(capture.id.uuidString)")
                    }
                }
            }
            .disabled(audio.isBusy || model.isChangingProject)
            .padding().frame(maxWidth: .infinity, alignment: .leading).workbenchPanel(cornerRadius: 12)
        }
    }
}

private struct WorkflowMediaPreviewPanel: View {
    let session: ProjectSession
    let controller: WorkflowController
    let reference: WorkflowAssetReference
    @State private var ready = false
    @State private var requestID = UUID()
    @Environment(\.dLanguageStore) private var languageStore
    var body: some View {
        VStack(spacing: 14) {
            if ready {
                if reference.kind == .video {
                    VideoPreview(url: session.videoPreviewURL, identity: session.videoPreviewIdentity)
                } else {
                    HStack {
                        Button(languageStore?.text("workflow.preview.play", fallback: "播放") ?? "播放") { session.playWorkflowAudio(reference, requestID: requestID) }
                        Button(languageStore?.text("workflow.preview.pause", fallback: "暂停") ?? "暂停") { session.pauseWorkflowAudio(reference, requestID: requestID) }
                    }
                    WorkflowTechnicalDetails(value: reference.assetID.uuidString)
                }
            } else { Text(controller.errorMessage != nil ? workflowText(languageStore, controller.errorCode ?? "workflow.stepStatus.failed", arguments: controller.errorArguments ?? [:]) : workflowText(languageStore, "workflow.preview.preparing")) }
        }
        .workbenchSheetTextPadding()
        .task(id: reference) { ready = await session.prepareWorkflowPreview(reference, controller: controller, requestID: requestID) != nil }
        .onDisappear { session.endWorkflowPreview(reference, requestID: requestID) }
    }
}

#if DEBUG
/// Records AppKit's first paint pass inside the live canvas, not a SwiftUI appearance or a display scanout.
private struct FinderCanvasDrawMarker: NSViewRepresentable {
    let record: @MainActor () -> Void

    final class Marker: NSView {
        var record: (@MainActor () -> Void)?
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let window, window.isVisible, !isHiddenOrHasHiddenAncestor,
                  visibleRect.intersects(dirtyRect), let record else { return }
            self.record = nil
            record()
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        view.record = record
        return view
    }
    func updateNSView(_ nsView: Marker, context: Context) {}
}
#endif
