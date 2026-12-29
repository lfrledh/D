import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

/// Per-mounted-canvas camera. Only the surface and zoom control observe zoom;
/// navigation bookkeeping does not invalidate the libraries or workspace shell.
@MainActor @Observable
final class WorkflowCanvasCameraPresentation {
    var zoom: CGFloat = 1
    // One latest native measurement per canvas. Only the Fit leaf observes its
    // changing dimensions; the workspace needs the initial availability transition.
    var viewport: WorkflowCanvasViewportMeasurement?
    var hasViewport = false
    func recordViewport(_ value: WorkflowCanvasViewportMeasurement) {
        guard viewport != value else { return }
        viewport = value
        if !hasViewport { hasViewport = true }
    }
    @ObservationIgnored var visibleCenter = CGPoint(x: 550, y: 426)
    @ObservationIgnored var insertionPoint = CGPoint(x: 170, y: 130)
    @ObservationIgnored var context: WorkflowCanvasViewContext?
    @ObservationIgnored var owner: ObjectIdentifier?
    @ObservationIgnored var restoredOwner: ObjectIdentifier?
    @ObservationIgnored var pendingFirstFit: WorkflowCanvasViewContext?
    @ObservationIgnored var restoringCenter: CGPoint?

    init(context: WorkflowCanvasViewContext? = nil, owner: ObjectIdentifier? = nil) {
        self.context = context; self.owner = owner
    }
}

/// Construct the binding while evaluating a camera-only child, not the workspace
/// GeometryReader (Binding construction may read its initial value).
struct WorkflowCanvasCameraScope<Content: View>: View {
    let camera: WorkflowCanvasCameraPresentation
    let controller: WorkflowController
    let context: WorkflowCanvasViewContext
    let changed: () -> Void
    @ViewBuilder let content: (Binding<CGFloat>) -> Content

    var body: some View {
        content(Binding(get: { camera.zoom }, set: { value in
            let current = WorkflowCanvasViewContext(projectID: controller.projectID,
                rootGraphID: controller.rootGraph?.id,
                bodyPath: controller.bodyPath.map(WorkflowCanvasBodyLocation.init), instanceID: controller.projectInstanceID)
            guard camera.owner == ObjectIdentifier(controller),
                  camera.context == context, current == context else { return }
            camera.restoringCenter = nil // A new user zoom supersedes a pending restoration.
            camera.zoom = value
            changed()
        }))
    }
}

struct WorkflowCanvasFitScope<Content: View>: View {
    let camera: WorkflowCanvasCameraPresentation
    let targetWidth: CGFloat
    @ViewBuilder let content: (Bool) -> Content
    var body: some View {
        let ready = camera.viewport?.permitsFit(targetWidth: targetWidth) == true
        #if DEBUG
        let _ = WorkflowCanvasUpdateProbe.fitReady?(ready)
        #endif
        return content(ready)
    }
}

/// Zooming changes the percentage label's width. Keep that measurement here so
/// it repositions the tools without rebuilding the canvas shell and libraries.
struct WorkflowCornerToolsPlacement<Content: View>: View {
    @Binding var top: CGFloat?
    let frame: (CGFloat) -> CGRect
    @ViewBuilder let content: () -> Content
    @State private var width: CGFloat = 0
    var body: some View {
        let placed = frame(width)
        content()
            .fixedSize().onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .position(x: placed.midX, y: placed.midY)
            .onChange(of: placed.minY, initial: true) { _, y in top = y }
    }
}

enum WorkflowCanvasAssetIdentity {
    static func payload(_ item: WorkflowCanvasTransfer) -> (project: UUID, instance: UUID?, asset: UUID)? {
        switch item {
        case .asset(let project, let asset): return (project, nil, asset)
        case .assetInstance(let project, let instance, let asset): return (project, instance, asset)
        default: return nil
        }
    }

    static func acceptsOwnProject(projectID: UUID, instanceID: UUID?, assetID: UUID,
                                  currentProjectID: UUID?, currentInstanceID: UUID?,
                                  acceptsLegacyAsset: ((UUID, UUID) -> Bool)?) -> Bool {
        guard currentProjectID == projectID, let currentInstanceID else { return false }
        if let instanceID { return instanceID == currentInstanceID }
        return acceptsLegacyAsset?(projectID, assetID) ?? (currentInstanceID == projectID)
    }
}

// Old records retain their raw diagnostics; only stable metadata selects UI text.
@MainActor
func workflowRecoveryProgressText(_ value: String, language: UILanguageStore?) -> String {
    value
}

@MainActor
func workflowRecoveryErrorText(_ value: String, runs: [WorkflowRun], language: UILanguageStore?) -> String {
    workflowText(language, "workflow.stepStatus.failed")
}

/// Native presentation for editable workflow graphs. Persistence and execution remain owned by
/// ``WorkflowController``; this view never reads files or starts inference directly.
@MainActor
public struct WorkflowCanvasView: View {
    @Environment(\.quickCanvasNotice) var quickNotice
    @Environment(\.workbenchSaveAction) var sharedSaveCommand
    let controller: WorkflowController
    let nodeTags: ModelNodeTagStore
    let metadata: SharedLibraryStore?
    let onTextModel: () -> Void
    let onImageModel: () -> Void
    let onManageModels: () -> Void
    let onNestedModel: (WorkflowController.ScopedSelection) -> Void
    let onAdditionalModel: (WorkflowModelKind) -> Void
    let onImport: (UUID) -> Void
    let onRecord: (UUID) -> Void
    let onImportAsset: () -> Void
    let onDropFile: (URL) async -> Bool
    let onDropCanvasFile: @MainActor (URL, CGPoint) async -> Bool
    let onQuickUse: ((WorkflowNode) -> Void)?
    let libraryContent: ((WorkflowCanvasLibraryMode, @escaping () -> CGPoint?, @escaping () -> Void) -> AnyView)?
    let libraryHeaderContent: ((WorkflowCanvasLibraryMode) -> AnyView)?
    let libraryProjectName: String
    let onSharedAssetDrop: ((UUID, UUID?, UUID, CGPoint, WorkflowCanvasInsertionTarget) -> Bool)?
    let acceptsLegacyAsset: ((UUID, UUID) -> Bool)?
    let onDestination: () -> Void
    let onPublishText: () -> Void
    @Environment(\.workbenchNavigationSource) private var navigationSource
    let publishDocumentDescription: String?
    var onExpandLibrary: ((WorkflowCanvasLibraryMode, WorkflowLibraryContext?, @escaping () -> Void, WorkflowContainerNavigation) -> Void)? = nil
    let destinationEnabled: Bool
    let onReturnText: (WorkflowAssetReference) -> Void
    let captureControls: AnyView
    var nodeSizeObserver: ((UUID, CGSize) -> Void)?
    var portCenterObserver: (([WorkflowPortIdentity: CGPoint]) -> Void)?
    private var viewportLockObserver: ((Bool) -> Void)?
    var scrollObserver: ((WorkflowCanvasViewContext, WorkflowCanvasScrollObservation) -> Void)?

    #if DEBUG
    /// Seeds the production page state for offscreen layout fixtures. This does
    /// not claim a tab click; normal selection/Undo never becomes navigation.
    func startingPanels(_ panels: WorkflowWorkspacePanels) -> Self {
        var copy = self; copy._panelsState = State(initialValue: panels); copy._activityVisible = State(initialValue: panels.runID != nil); copy._recordsDetail = State(initialValue: panels.runID != nil); return copy
    }
    #endif

    // Read-only layout observation; never rewrites stored node positions.
    func observingNodeSizes(_ observer: @escaping (UUID, CGSize) -> Void) -> Self {
        var copy = self; copy.nodeSizeObserver = observer; return copy
    }

    func observingPortCenters(_ observer: @escaping ([WorkflowPortIdentity: CGPoint]) -> Void) -> Self {
        var copy = self; copy.portCenterObserver = observer; return copy
    }

    func observingViewportLock(_ observer: @escaping (Bool) -> Void) -> Self {
        var copy = self; copy.viewportLockObserver = observer; return copy
    }

    func observingScroll(_ observer: @escaping (WorkflowCanvasViewContext, WorkflowCanvasScrollObservation) -> Void) -> Self {
        var copy = self; copy.scrollObserver = observer; return copy
    }

    #if DEBUG
    func testingOverlayState(_ state: WorkbenchSidebarState) -> Self {
        var copy = self; copy._overlayState = State(initialValue: state); return copy
    }
    #endif

    @Environment(\.workbenchContentVisible) var contentVisible
    @Environment(\.dLanguageStore) var languageStore

    @Environment(\.chatDisplayPreferences) var displayPreferences
    @Environment(\.colorScheme) var colorScheme
    var palette: WorkbenchPalette { displayPreferences.resolvedAppearance.palette(for: colorScheme) }
    @State var runDockWidth: CGFloat = 0
    @State var dockStackHeight = WorkbenchDesign.Height.runDock + 16
    @State var cornerToolsTop: CGFloat?
    @State var captureWidth: CGFloat = 0
    @State var nodeToolDetails: WorkflowFixedToolPresentation?
    @State var filterInspector: WorkflowFilterInspectorProjection?
    @State var commandScope = WorkbenchCommandScope()
    @State var narrowLibrary = false
    @Environment(\.workbenchSidebars) private var sharedSidebars
    var sidebars: WorkbenchSidebarState { sharedSidebars ?? overlayState }
    @State var runSettingsVisible = false
    @State var runOptions = WorkflowWorkspaceRunOptions()
    @State var recordsDetail = false
    @State var reviewTarget: WorkflowCallReference?
    @State var visitedRecords = false
    @State var visitedRecordsDetail = false
    @State private var overlayState = WorkbenchSidebarState(leading: true, trailing: true)
    var showLibrary: Bool { get { sidebars.trailing } nonmutating set { sidebars.trailing = newValue } }
    @Environment(\.workflowViewerModel) var viewerModel
    @State var resourceCategory:WorkflowResourceCategory = .all
    @State var planInputLabels:[UUID:String]=[:]
    @State var visitedResources:Set<WorkflowResourceCategory>=[.all]
    @State var resourceContext:WorkflowLibraryContext?
    @State var returnResourceCategory: WorkflowResourceCategory?
    @State var activityVisible=false
    @State var workspaceDraft:WorkflowWorkspaceRunDraft?
    @State var pendingHistoryRetry:WorkflowCallReference?
    @State var panelsState = WorkflowWorkspacePanels()
    @State var visitedPreparation: Set<WorkflowWorkspacePanels.Preparation> = [.models]
    @State var visitedOutput: Set<WorkflowWorkspacePanels.Output> = [.overview]
    var showInspector: Bool { get { sidebars.leading } nonmutating set { sidebars.leading = newValue } }
    @State var camera = WorkflowCanvasCameraPresentation()
    @State var canvasTool: WorkflowCanvasTool = .pointer
    @State var measuredCardSizes: [UUID: CGSize] = [:]
    @State var navigationRequest: WorkflowCanvasNavigationRequest?
    @State var viewportInteractionLocked = false
    @FocusState var workspaceKeyboardFocused: Bool
    @State private var localViewStates = WorkflowCanvasViewStateStore()
    private var persistedViewStates: WorkflowCanvasViewStateStore?
    var viewStates: WorkflowCanvasViewStateStore { persistedViewStates ?? localViewStates }
    @State var pendingConnection: WorkflowPendingConnection?
    @State var selectedConnectionID: UUID?
    @State var runPreview: WorkflowRunPreview?
    @State var pendingTextFocus: UUID?
    @State var runTarget: WorkflowRunTarget?
    @State var runRange = 0
    @State private var scopePresentation: WorkflowScopePresentation?
    @State var extractSelection = false
    @State var toolsPresented = false
    @State var interfacePresented = false
    @State var portLegendPresented = false

    public init(
        controller: WorkflowController,
        onTextModel: @escaping () -> Void,
        onImageModel: @escaping () -> Void,
        onImport: @escaping (UUID) -> Void,
        onDestination: @escaping () -> Void,
        onPublishText: @escaping () -> Void,
        onReturnText: @escaping (WorkflowAssetReference) -> Void,
        onAdditionalModel: @escaping (WorkflowModelKind) -> Void = { _ in },
        onManageModels: @escaping () -> Void = {},
        onNestedModel: @escaping (WorkflowController.ScopedSelection) -> Void = { _ in },
        onRecord: @escaping (UUID) -> Void = { _ in },
        nodeTags: ModelNodeTagStore? = nil,
        metadata: SharedLibraryStore? = nil,
        onImportAsset: @escaping () -> Void = {},
        onDropFile: @escaping (URL) async -> Bool = { _ in false },
        onDropCanvasFile: @escaping @MainActor (URL, CGPoint) async -> Bool = { _, _ in false },
        onQuickUse: ((WorkflowNode) -> Void)? = nil,
        libraryContent: ((WorkflowCanvasLibraryMode, @escaping () -> CGPoint?, @escaping () -> Void) -> AnyView)? = nil,
        libraryHeaderContent: ((WorkflowCanvasLibraryMode) -> AnyView)? = nil,
        libraryProjectName: String = "",
        onSharedAssetDrop: ((UUID, UUID?, UUID, CGPoint, WorkflowCanvasInsertionTarget) -> Bool)? = nil,
        acceptsLegacyAsset: ((UUID, UUID) -> Bool)? = nil,
        captureControls: AnyView = AnyView(EmptyView()),
        publishDocumentDescription: String? = nil,
        destinationEnabled: Bool = true
    ) {
        self.controller = controller
        self.captureControls = captureControls
        self.nodeTags = nodeTags ?? ModelNodeTagStore()
        self.metadata = metadata
        self.onTextModel = onTextModel
        self.onImageModel = onImageModel
        self.onAdditionalModel = onAdditionalModel
        self.onManageModels = onManageModels
        self.onNestedModel = onNestedModel
        self.onImport = onImport
        self.onRecord = onRecord
        self.onImportAsset = onImportAsset
        self.onDropFile = onDropFile
        self.onDropCanvasFile = onDropCanvasFile
        self.onSharedAssetDrop = onSharedAssetDrop
        self.acceptsLegacyAsset = acceptsLegacyAsset
        self.onQuickUse = onQuickUse; self.libraryContent = libraryContent
        self.libraryHeaderContent = libraryHeaderContent
        self.libraryProjectName = libraryProjectName
        self.onDestination = onDestination
        self.onPublishText = onPublishText
        self.publishDocumentDescription = publishDocumentDescription; self.destinationEnabled = destinationEnabled
        self.onReturnText = onReturnText
        _camera = State(initialValue: WorkflowCanvasCameraPresentation(context: WorkflowCanvasViewContext(projectID: controller.projectID,
            rootGraphID: controller.rootGraph?.id,
            bodyPath: controller.bodyPath.map(WorkflowCanvasBodyLocation.init), instanceID: controller.projectInstanceID), owner: ObjectIdentifier(controller)))
    }

    func rememberingCanvas(in store: WorkflowCanvasViewStateStore) -> Self {
        var copy = self; copy.persistedViewStates = store; return copy
    }
    func expandingLibrary(_ action: ((WorkflowCanvasLibraryMode, WorkflowLibraryContext?, @escaping () -> Void, WorkflowContainerNavigation) -> Void)?) -> Self {
        var copy = self; copy.onExpandLibrary = action; return copy
    }
    var containerNavigation: WorkflowContainerNavigation {
        WorkflowContainerNavigation(reveal: revealLibrary, source: { call in
            guard let run = controller.runs.first(where: { $0.id == call.address.runID }),
                  let record = WorkflowWorkspacePanels.records(in: run).first(where: { $0.id == call.stepID && $0.address == call.address }) else { return }
            if record.step.status == .waiting, run.status != .saving, run.planCheckpoint?.state != .paused {
                inspectPending(run, call: record)
                return
            }
            panelsState.selectRun(run.id); panelsState.selectResult(node: record.step.node.id, call: call)
            activityVisible = true; recordsDetail = true; workspaceDraft = nil; runSettingsVisible = false
        })
    }
    public var body: some View {
        #if DEBUG
        let _ = WorkflowCanvasUpdateProbe.canvasBody?()
        let _ = WorkflowCanvasUpdateProbe.workspace?(.init(draftTarget:workspaceDraft?.target,open:{id,mode in setRunTarget(id);runRange=mode;presentWorkspacePlan(id,mode:mode)},target:setRunTarget,range:setRunRange))
        #endif
        canvasContent
        .environment(\.workflowContainerNavigation, containerNavigation)
        .environment(\.workbenchMenuContext, canvasMenuContext)
        .workbenchConfirmation(text("workflow.scope.rerunCall","重新运行具体调用"),isPresented:Binding(get:{pendingHistoryRetry != nil},set:{if !$0 { pendingHistoryRetry=nil }})) {
            Button(workspaceText(languageStore, "cancel"),role:.cancel) { pendingHistoryRetry=nil }.keyboardShortcut(.cancelAction)
            Button(workspaceText(languageStore, "retryFrozen")) {
                if let call=pendingHistoryRetry { pendingHistoryRetry=nil;Task { await controller.rerunCall(call) } }
            }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
        } message: { Text(workspaceText(languageStore, "retryHistoryExplanation")) }
        .workbenchSheet(item: $nodeToolDetails, title: workflowText(languageStore, "canvas.tool.fixedTitle"), size: .read) { request in
            WorkflowFixedToolSheet(controller: controller, reference: request.reference,
                onCopy: {
                    nodeToolDetails = nil
                    rememberViewContext()
                    controller.openToolCopy(request.reference, suffix: workflowText(languageStore, "workflow.language.tools.copySuffix"))
                })
        }
        .workbenchSheet(isPresented: $toolsPresented, title: workflowText(languageStore, extractSelection ? "workflow.language.tools.selectionTitle" : "workflow.language.tools.title"), size: .form) {
            WorkflowToolPanel(controller: controller, selectionOnly: extractSelection)
                .workbenchPresentation()
        }
        .workbenchSheet(isPresented: $interfacePresented, title: workflowText(languageStore, "childPanel.name.interface"), size: .read) {
            if let graph = controller.graph {
                WorkbenchScrollView {
                    WorkflowGraphInterfaceEditor(graph: Binding(
                        get: { controller.graph?.id == graph.id ? controller.graph! : graph },
                        set: { controller.updateInterface($0.interface, in: graph.id) }),
                        registry: controller.registry, tools: controller.tools).padding()
                }.workbenchPresentation()
            }
        }
        .onChange(of: controller.graph?.id) { _, _ in
            pendingConnection = nil
            selectedConnectionID = nil
            runPreview = nil
        }
        .onChange(of: runContext) { _, _ in
            reviewTarget = nil
            workspaceDraft = nil; planInputLabels = [:]; runRange = 0
            runPreview = nil; scopePresentation = nil; runOptions.choices = [:]
        }
        .onChange(of: ObjectIdentifier(controller)) { _, _ in
            panelsState = .init(); workspaceDraft=nil;runOptions = .init();runSettingsVisible=false;recordsDetail=false;visitedRecords=false;visitedRecordsDetail=false;resourceContext=nil;returnResourceCategory=nil
            camera.owner = ObjectIdentifier(controller)
            restoreInitialViewContext()
        }
        .onChange(of: panelsState.preparation) { _, tab in visitedPreparation.insert(tab) }
        .onChange(of: panelsState.output) { _, tab in visitedOutput.insert(tab) }
        .onChange(of: resourceCategory) { _,tab in visitedResources.insert(tab) }
        .onChange(of: controller.graph) { _, _ in
            if let runTarget, runTarget.context == runContext, !runTarget.isCurrent(in: controller) {
                self.runTarget = nil
                viewStates.rememberTarget(nil, for: viewContext)
            }
            if let runPreview, !runPreview.isCurrent(in: controller) { self.runPreview = nil }
        }
        .onChange(of: selectedConnectionID) { _, value in
            if value != nil { revealInspector() }
        }
        .onChange(of: controller.graph?.connections) { _, connections in
            if let selectedConnectionID,
               connections?.contains(where: { $0.id == selectedConnectionID }) != true {
                self.selectedConnectionID = nil
            }
        }
        .onChange(of: viewContext) { _, next in
            // Opening the remembered graph changes this value after that graph was
            // already restored. A second pass would drop its pending first fit.
            guard camera.owner != ObjectIdentifier(controller) || camera.context != next else { return }
            if camera.restoredOwner == ObjectIdentifier(controller) { restoreViewContext(next) }
            else { restoreInitialViewContext() }
        }
        .onAppear { restoreInitialViewContext() }
        .onDisappear {
            viewStates.flush()
            if camera.owner == ObjectIdentifier(controller) { camera.owner = nil; camera.context = nil }
        }
        .onChange(of: viewportInteractionLocked) { _, locked in viewportLockObserver?(locked) }
        .onChange(of: controller.selectedNodeIDs) { _, ids in
            if !ids.isEmpty {
                controller.selectedNodeID = ids.count == 1 ? ids.first : nil
                selectedConnectionID = nil
            }
        }
        .onChange(of: controller.selectedNodeID) { _, value in
            if value != nil { selectedConnectionID = nil }
            rememberViewContext()
        }
    }

    private var canvasContent: some View {
        GeometryReader { viewport in
            panels(height: viewport.size.height, width: viewport.size.width)
                .frame(width: viewport.size.width, height: viewport.size.height)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workflow-canvas-workspace")
                .overlay(alignment: .top) {
                    if navigationSource == nil {
                        WorkbenchNavigationShell { Color.clear.frame(width: WorkbenchDesign.Shell.modeGroupWidth, height: WorkbenchDesign.Height.control) } context: {
                            WorkbenchWorkflowNavigation(controller: controller, commands: canvasCommands)
                        }
                        .onDrop(of: WorkflowPanelDropRefusal.toolbarTypes(canvasActive: true), delegate: WorkflowPanelDropRefusal())
                        .padding(.top, navigationTop)
                    }
                }

        }
        .frame(minWidth: WorkflowCanvasLayoutPolicy.minimumVisibleWidth,
               minHeight: WorkflowCanvasLayoutPolicy.minimumVisibleHeight)
        // Keyboard focus belongs to the workspace boundary. Inferring its ring
        // from changing node/glass pixels rasterizes the whole workspace during
        // interaction; an explicit focus-only shape leaves child focus and hits intact.
        .contentShape(.focusEffect, Rectangle())
        .focusable()
        .focusEffectDisabled()
        .focused($workspaceKeyboardFocused)
        .onChange(of: contentVisible) { _, visible in
            if !visible { workspaceKeyboardFocused = false }
        }
        .workflowKeyboardCommands(performKeyboardCommand)
        .background(WorkbenchCommandWindow(scope: commandScope))
        .focusedSceneValue(\.workbenchCanvas, contentVisible ? canvasCommands : nil)
        .background {
            if let navigationSource {
                let commands = canvasCommands
                NavigationPublication(source: navigationSource, stamp: navigationStamp(commands), commands: commands)
                    .frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .workbenchPopover(isPresented: $portLegendPresented, title: workflowText(languageStore, "childPanel.name.legend")) { portLegend }

    }
    /// A retained page can outlive its parent SwiftUI scene and change window.
    /// Publish once after attachment or a semantic change, and retire only the
    /// registration installed by this exact mounted view.
    private struct NavigationPublication: NSViewRepresentable {
        let source: WorkflowNavigationSource
        let stamp: NavigationStamp
        let commands: WorkbenchCanvasCommands

        final class Registration: NSView {
            weak var source: WorkflowNavigationSource?
            var stamp: NavigationStamp?
            var commands: WorkbenchCanvasCommands?
            private var queued = false
            private weak var publishedWindow: NSWindow?
            private var publishedStamp: NavigationStamp?

            func synchronize() {
                guard !queued else { return }
                queued = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    queued = false
                    guard let source else { return }
                    if let window, let stamp, stamp.visible, let commands {
                        guard source.owner != ObjectIdentifier(self) || window !== publishedWindow || stamp != publishedStamp else { return }
                        publishedWindow = window
                        publishedStamp = stamp
                        source.owner = ObjectIdentifier(self)
                        source.commands = commands
                    } else if window == nil {
                        retire()
                    }
                }
            }
            func retire() {
                publishedWindow = nil
                publishedStamp = nil
                if source?.owner == ObjectIdentifier(self) {
                    source?.owner = nil
                    source?.commands = nil
                }
            }
            override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); synchronize() }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
        func makeNSView(context: Context) -> Registration { Registration() }
        func updateNSView(_ view: Registration, context: Context) {
            let changed = view.source !== source || view.stamp != stamp
            if view.source !== source { view.retire() }
            view.source = source
            view.commands = commands
            view.stamp = stamp
            if changed { view.synchronize() }
        }
        static func dismantleNSView(_ view: Registration, coordinator: ()) {
            view.retire()
            view.source = nil
            view.commands = nil
        }
    }

    private struct NavigationStamp: Equatable {
        struct Item: Equatable { let title: String; let enabled: Bool }
        let context: String
        let visible: Bool
        let document: String?
        let availableGraphs: [UUID]
        let pending: Set<SavingTarget>
        let items: [Item]
    }

    private func navigationStamp(_ commands: WorkbenchCanvasCommands) -> NavigationStamp {
        let actions = commands.workflow + commands.templates + commands.workflowChoices.map(\.command)
            + [commands.save, commands.retrySave, commands.createCustomNode, commands.manageNodes].compactMap { $0 }
        return NavigationStamp(context: commands.navigationContextID, visible: contentVisible,
            document: commands.documentDescription, availableGraphs: controller.graphs.map(\.id),
            pending: pendingSavingTargets, items: actions.map { .init(title: $0.title, enabled: $0.isEnabled) })
    }

    var canvasMenuContext: String {
        ["canvas", String(describing: ObjectIdentifier(controller)), String(describing: controller.projectID),
         String(describing: controller.projectInstanceID), String(describing: controller.bodyPath),
         controller.rootGraph?.revision.uuidString ?? "none", controller.rootGraph?.id.uuidString ?? "none",
         controller.graph?.id.uuidString ?? "none", controller.graph?.revision.uuidString ?? "none"].joined(separator: ":")
    }

    private func performKeyboardCommand(_ command: WorkflowKeyboardCommand) -> Bool {
        guard !toolsPresented, !interfacePresented else { return false }
        switch command {
        case .leftTools:
            let tabs = WorkflowWorkspacePanels.Preparation.allCases
            panelsState.selectPreparation(tabs[((tabs.firstIndex(of: panelsState.preparation) ?? 0) + 1) % tabs.count]); showInspector = true
        case .rightTools:
            let tabs = WorkflowResourceCategory.allCases
            resourceCategory = tabs[((tabs.firstIndex(of: resourceCategory) ?? 0) + 1) % tabs.count]; showLibrary = true
        case .activity: panelsState.output = .overview; activityVisible = true; recordsDetail = false; workspaceDraft = nil; runSettingsVisible = false
        case .pointer: guard !viewportInteractionLocked else { return false }; canvasTool = .pointer
        case .hand: guard !viewportInteractionLocked else { return false }; canvasTool = .hand
        case .undo: guard controller.canEditCanvas, controller.canUndo else { return false }; controller.undo()
        case .redo: guard controller.canEditCanvas, controller.canRedo else { return false }; controller.redo()
        case .showAll:
            guard let canvasViewport = camera.viewport, !viewportInteractionLocked else { return false }
            fitAllNodes(targetWidth: canvasViewport.clip.width)
        case .runCheck:
            guard controller.canEditCanvas, let target = validRunTarget else { return false }
            presentWorkspacePlan(target.id, mode: runRange)
        case .search, .tags, .preview: return false
        }
        return true
    }

    func continuationStrip(_ note: QuickCanvasNotice, name: String) -> some View {
        HStack(spacing: 8) {
            if let failure = note.failure {
                WorkbenchIssueText(raw: failure.reason, key: failure.code, arguments: failure.arguments ?? [:])
                Button(workflowText(languageStore, "chat.knowledgePanel.retrySavingRawOrderingNoInference"), action: note.action)
                    .disabled(controller.isSaving).accessibilityIdentifier("quick-continue-retry")
            } else {
                Text(workflowText(languageStore, note.result.message, arguments: ["name": name]))
                    .fixedSize(horizontal: false, vertical: true)
                if let id = note.node, controller.graph?.nodes.contains(where: { $0.id == id }) == true {
                    Button(workflowText(languageStore, "quick.continue.addNext"), action: note.action)
                        .disabled(!controller.canEditCanvas).accessibilityIdentifier("quick-continue-next")
                }
            }
            Button(CommonText.closePanel.text(languageStore), systemImage: "xmark", action: note.close)
                .labelStyle(.iconOnly)
        }
        .font(.callout).padding(10).workbenchPanel(in: RoundedRectangle(cornerRadius: WorkbenchDesign.Space.block))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quick-continue-status")
    }

    private func revealInspector() {
        showInspector = true
        narrowLibrary = false
        panelsState.selectPreparation(.configuration)
    }

    @Environment(\.workbenchNavigationTop) var navigationTop
    @Environment(\.workbenchNavigationModeWidth) var navigationModeWidth
    @Environment(\.workbenchWindowControlSize) private var windowControlSize
    static let canvasInset: CGFloat = 16
}

struct WorkflowFixedToolPresentation: Identifiable {
    let reference: WorkflowToolReference
    var id: String { reference.id.uuidString + ":\(reference.version):" + reference.digest }
}

/// Only the heading receives a projected copy. Edits and technical details keep
/// the saved field (including the empty string that follows the default).
struct WorkflowInspectorModel {
    let headingNode: WorkflowNode
    let selection: WorkflowModelResolution?
    var identity: String? { selection?.identity }
    var automatic: Bool { selection?.isAutomatic == true }

    init(node: WorkflowNode, selection: WorkflowModelResolution?) {
        self.selection = selection
        var copy = node
        if let id = selection?.identity { copy.parameters["modelID"] = .text(id) }
        headingNode = copy
    }

    @MainActor func fieldName(definition: WorkflowOperationDefinition, choices: [WorkflowModelChoice],
                              language: UILanguageStore?) -> String {
        let name = WorkbenchModelCard.selectedName(definition: definition, modelID: identity,
            choices: choices, language: language)
            ?? consistencyText(language, identity == nil ? "copy.noModel" : "copy.boundModelUnavailable")
        return automatic ? name + " · " + workflowText(language, "memory.automatic") : name
    }
}

/// Both menus act on the displayed choice. A blocked or masked preference
/// remains independently removable without changing the current node or draft.
@MainActor @WorkbenchMenuBuilder
func workflowModelPreferenceRows(owner: ProjectSession, operation: String, quick: Bool,
                                 selection: WorkflowModelResolution?, language: UILanguageStore?,
                                 isCurrent: @escaping @MainActor () -> Bool,
                                 report: @escaping @MainActor (DIssue) -> Void) -> WorkbenchMenuRows {
    if let store = owner.currentStore, owner.modelLibrary != nil, !owner.isTemporaryChatWorkspace,
       let definition = WorkflowRegistry.standard.operation(operation)?.definition, definition.modelKind != nil {
        let saved = owner.workflowModelPreference(operation: operation, quick: quick)
        let current = {
            owner.currentStore === store && !owner.isChangingProject && !owner.isBusy && isCurrent() &&
                owner.workflowModelPreference(operation: operation, quick: quick) == saved
        }
        let update: (String?) -> Void = { identity in
            Task { @MainActor in
                let changed = await owner.preferWorkflowModel(identity, operation: operation, quick: quick) {
                    guard current() else { return false }
                    guard let identity else { return true }
                    let manual = selection?.source == .manual ? identity : nil
                    return owner.workflowSelection(operation: operation, manual: manual) == selection
                }
                if !changed, current() {
                    let code = "workflow.model.preferenceFailed"
                    report(.init(workflowText(language, code), code: code))
                }
            }
        }
        WorkbenchMenuDivider()
        let selected = saved != nil && selection?.identity == saved
        WorkbenchMenuAction(workflowText(language, quick ? "workflow.model.preferQuick" : "workflow.model.preferProject"),
                            checked: selected) {
            if let identity = selection?.identity { update(identity) }
        }.disabled(selected || selection?.identity == nil || selection?.blocker != nil || !current()).validation(current)
        if let saved {
            let name = WorkbenchModelCard.selectedName(definition: definition, modelID: saved,
                choices: owner.explicitModelChoices, language: language) ?? saved
            WorkbenchMenuAction(workflowText(language, quick ? "workflow.model.clearQuick" : "workflow.model.clearProject",
                                             arguments: ["model": name])) {
                update(nil)
            }.disabled(!current()).validation(current)
        }
    }
}

struct WorkflowNodeInspector: View {
    @State private var samplingFocus = QwenSamplingFocus()
    @State private var videoFieldText: [String: String] = [:]
    let controller: WorkflowController
    var metadata: SharedLibraryStore? = nil
    var filterInspector: WorkflowFilterInspectorProjection? = nil
    var menu: WorkflowNodeMenu? = nil
    @Binding var pendingTextFocus: UUID?
    let node: WorkflowNode?
    let readOnly: Bool
    let onTextModel: () -> Void
    let onImageModel: () -> Void
    let onAdditionalModel: (WorkflowModelKind) -> Void
    let onImport: (UUID) -> Void
    let onRecord: (UUID) -> Void
    let onReturnText: (WorkflowAssetReference) -> Void
    let onPlan: (UUID, Bool) -> Void
    let onPlanRange: (UUID, Int) -> Void
    let onQuickUse: ((WorkflowNode) -> Void)?
    let onOpenBody: (UUID, String) -> Void
    let onOpenTool: (WorkflowToolReference) -> Void
    var revealLibrary: ((WorkflowLibraryContext) -> Void)? = nil
    var resultsOnly = false
    var resultRunID: UUID? = nil
    var exactResult = false
    var resultRecord: WorkflowPlanCallRecord? = nil
    @Environment(\.workflowViewerModel) private var viewerModel
    @Environment(\.dLanguageStore) private var languageStore
    @Environment(\.workbenchModelReadiness) private var modelReadiness
    @State private var scopePresentation: WorkflowScopePresentation?
    @State private var fixedToolPresentation: WorkflowFixedToolPresentation?
    @State private var pendingCall: WorkflowCallReference?
    @State private var showHistory = false
    @State private var showTechnical = false

    var body: some View {
        WorkbenchScrollView {
            if let node {
                VStack(alignment: .leading, spacing: WorkbenchDesign.Space.iconLabelGap) {
                    if !resultsOnly {
                    let model = WorkflowInspectorModel(node: node, selection: controller.modelSelection(for: node))
                    nodeHeading(model.headingNode)
                    if node.operationID == WorkflowAssetContainer.filterID {
                        filterProperties(node, model: model)
                    } else {
                    let inside = WorkflowToolModelInspector.content(for: node, controller: controller)
                    identity(node, model: model, internalModels: inside)
                    WorkflowRegistrationView(node: node, controller: controller)
                    if node.operationID == "d.video.generate", let graph = controller.graph,
                       let target = WorkflowVideoPresetAction(node: node, graph: graph) {
                        videoPresets(target)
                    }
                    if node.operationID == "d.music.generate" {
                        musicCapabilities
                    }
                    if let inside { WorkflowToolModelInspector(controller: controller, call: node, content: inside, readOnly: readOnly) }
                    else { parameters(node, model: model) }
                    if WorkflowFormSupport.editsStructuredData(node.operationID) {
                        WorkflowNodeDataEditor(node: Binding(get: { controller.graph?.nodes.first(where: { $0.id == node.id }) ?? node }, set: { edited in
                            controller.setDataConfiguration(nodeID: node.id, value: edited.dataConfiguration)
                        }), availableRecordSchema: WorkflowFormSupport.connectedRecordFields(nodeID: node.id, graph: controller.graph, tools: controller.tools)).id(node.id).disabled(readOnly || !controller.canEditCanvas)
                    }
                    if node.operationID.hasPrefix("d.control."), node.operationID != "d.control.human", let graphID = controller.graph?.id {
                        WorkflowControlEditor(node: Binding(get: { controller.graph?.nodes.first(where: { $0.id == node.id }) ?? node }, set: { controller.updateNode($0, in: graphID) }), tools: controller.tools, onOpenBody: { slot in
                            if slot == "tool", case .invoke(let reference) = node.control {
                                fixedToolPresentation = .init(reference: reference)
                            }
                            else { onOpenBody(node.id, slot) }
                        }).id(node.id).disabled(readOnly || !controller.canEditCanvas)
                    }
                    ports(node)
                    }
                    } else {
                    execution(node)
                    if let record = resultRecord, controller.canRerunCall(record) {
                        Button(workflowText(languageStore, "workflow.scope.rerunCall")) {
                            pendingCall = .init(address: record.address, stepID: record.id)
                        }.disabled(readOnly || controller.isRunning || controller.hasPendingSaves)
                    }
                    if !exactResult {
                        DisclosureGroup(isExpanded: $showHistory) { history(node) } label: {
                            Text(workflowText(languageStore, "workflow.section.history"))
                        }
                    }
                    }
                }
                .padding(.bottom, WorkbenchDesign.Space.block)
            } else {
                ContentUnavailableView(
                    workflowText(languageStore, "workflow.inspector.empty"),
                    systemImage: "sidebar.right",
                    description: Text(workflowText(
                        languageStore,
                        "workflow.inspector.emptyDescription",
                        fallback: "检查参数、端口、输入身份、结果和运行历史。"
                    ))
                )
                    .padding(.top, 36)
            }
        }
        .environment(\.workbenchMenuContext, "inspector:\(ObjectIdentifier(controller)):\(controller.projectID):\(controller.projectInstanceID):\(controller.bodyPath):\(controller.rootGraph?.revision.uuidString ?? "none"):\(controller.graph?.id.uuidString ?? "none"):\(controller.graph?.revision.uuidString ?? "none"):\(node?.id.uuidString ?? "none"):\(resultRunID):\(resultRecord?.id):\(resultRecord?.address)")
        .accessibilityIdentifier("workflow-inspector")
        .onChange(of: node?.id) { _, _ in videoFieldText.removeAll() }
        .workbenchSheet(item: $scopePresentation, title: workflowText(languageStore, "workflow.scope.title"), size: .read) { request in
            WorkflowScopePanel(controller: controller, graphID: request.graphID, revision: request.revision, nodeID: request.nodeID, initialMode: request.mode).workbenchPresentation()
        }
        .workbenchSheet(item: $fixedToolPresentation, title: workflowText(languageStore, "canvas.tool.fixedTitle"), size: .read) { request in
            WorkflowFixedToolSheet(controller: controller, reference: request.reference,
                onCopy: {
                    fixedToolPresentation = nil
                    onOpenTool(request.reference)
                })
        }
        .workbenchConfirmation(workflowText(languageStore, "workflow.scope.rerunCall"),
               isPresented: Binding(get: { pendingCall != nil }, set: { if !$0 { pendingCall = nil } })) {
            Button(workflowText(languageStore, "workflow.scope.cancel"), role: .cancel) { pendingCall = nil }.keyboardShortcut(.cancelAction)
            Button(workspaceText(languageStore, "retryFrozen")) {
                if let reference = pendingCall { Task { await controller.rerunCall(reference) } }
                pendingCall = nil
            }.buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
        } message: {
            Text(workflowText(languageStore, "workflow.scope.callExplanation"))
        }
    }

    @ViewBuilder
    private func videoPresets(_ target: WorkflowVideoPresetAction) -> some View {
        WorkflowInspectorSection(workflowText(
            languageStore, "workflow.videoPresets.title", fallback: "视频参数预设"
        )) {
            ForEach(WorkflowVideoPresets.all) { preset in
                Button {
                    applyVideoPreset(preset, target: target)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(workflowText(
                            languageStore,
                            "workflow.videoPresets.\(preset.id).title",
                            fallback: preset.id
                        ))
                            .font(.callout.weight(.medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(workflowText(
                            languageStore,
                            "workflow.videoPresets.\(preset.id).detail",
                            fallback: "\(preset.width)×\(preset.height) · \(preset.frameCount)帧 · \(preset.frameRate)fps · \(preset.steps)步 · CFG \(preset.guidance.formatted()) · shift \(preset.scheduleShift.formatted())"
                        ))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption)
                            .foregroundStyle(.workbenchDetail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .buttonStyle(WorkbenchGlassButtonStyle())
                .disabled(readOnly || !controller.canEditCanvas)
                .accessibilityLabel(workflowText(
                    languageStore,
                    "workflow.videoPresets.\(preset.id).title",
                    fallback: preset.id
                ))
                .accessibilityValue(workflowText(
                    languageStore,
                    "workflow.videoPresets.\(preset.id).detail",
                    fallback: "\(preset.width)×\(preset.height) · \(preset.frameCount)帧 · \(preset.frameRate)fps · \(preset.steps)步 · CFG \(preset.guidance.formatted()) · shift \(preset.scheduleShift.formatted())"
                ))
                .accessibilityIdentifier("workflow-video-preset-\(preset.id)")
            }
            Text(workflowText(
                languageStore,
                "workflow.videoPresets.applyNotice",
                fallback: "只在明确选择时更新七项参数；不会运行，也不改变模型、提示、种子或内存预算。"
            ))
                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail)
            Text(workflowText(
                languageStore,
                "workflow.videoPresets.qualityNotice",
                fallback: "4步仅检查链路；完整短预览不保证成片质量；官方480p起点未在本机本轮验证。"
            ))
                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail)
        }
    }

    private var musicCapabilities: some View {
        WorkflowInspectorSection(workflowText(
            languageStore, "workflow.musicCapabilities.title", fallback: "MRT2 固定能力与边界"
        )) {
            Text(workflowText(
                languageStore,
                "workflow.musicCapabilities.conditioning",
                fallback: "25Hz（40ms）条件编码音高、起音和延续；同音声部合并，非零力度不编码，鼓当前不受约束。条件服从为近似，不保证精确复现。"
            ))
                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail)
            Text(workflowText(
                languageStore,
                "workflow.musicCapabilities.optionalNotes",
                fallback: "音符和和声均未提供时不约束音符；无和声时显式空音符列表发送所有音高OFF条件，而不是省略条件，但不保证静音；连接和声时仍与音符条件合并。"
            ))
                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail)
            Text(workflowText(
                languageStore,
                "workflow.musicCapabilities.output",
                fallback: "输出限WAV、48kHz、双声道、最长16秒。"
            ))
                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail)
            Text(workflowText(
                languageStore,
                "workflow.musicCapabilities.sampling",
                fallback: "固定采样：温度1.3、Top-k 40、MusicCoCa CFG 3、音符/鼓 CFG 1。"
            ))
                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                .foregroundStyle(.workbenchDetail)
        }
    }

    private func applyVideoPreset(_ preset: WorkflowVideoPreset, target: WorkflowVideoPresetAction) {
        guard !readOnly, controller.canEditCanvas,
              let graph = controller.graph,
              let replacement = target.replacement(in: graph, preset: preset) else { return }
        controller.updateNode(replacement, in: target.graphID)
    }

    private func nodeHeading(_ node: WorkflowNode) -> some View {
        let resolved = WorkflowNodeIdentity.resolve(node: node,
            definition: controller.registry.definition(for: node, tools: controller.tools),
            modelChoices: controller.modelChoices, assets: controller.availableAssets,
            tools: controller.tools, language: languageStore)
        return VStack(alignment: .leading, spacing: WorkbenchDesign.Space.textBaselineGap) {
            HStack {
                Text(WorkflowHumanPresentation.name(node, in: controller.graph?.nodes ?? [node], language: languageStore))
                    .font(.system(size: WorkbenchDesign.Font.title, weight: .semibold))
                Spacer(minLength: 0)
                if let menu {
                    if let projection = filterInspector, projection.nodeID == node.id,
                       projection.projectID == controller.projectID, projection.instanceID == controller.projectInstanceID,
                       projection.graphID == controller.graph?.id {
                        WorkflowAssetContainerView(controller: controller, node: node, presentation: projection.presentation)
                            .providingNodeChrome(hostsDetails: false) { candidateRows, _ in
                                AnyView(inspectorMenuButton(menu.rows(container: candidateRows)))
                            }
                    } else { inspectorMenuButton(menu.rows()) }
                }
            }
            if let detail = resolved.detail {
                Text(detail).font(.system(size: WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail).textSelection(.enabled)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, WorkbenchDesign.Space.labelInset).padding(.top, WorkbenchDesign.Space.iconLabelGap).padding(.bottom, WorkbenchDesign.Space.segmentGap)
    }

    private func inspectorMenuButton(_ rows: WorkbenchMenuRows) -> some View {
        WorkbenchMenu {
            rows
            if let node, let owner = viewerModel?.projectSession, owner.workflow === controller,
               let target = controller.modelSelectionTarget(nodeID: node.id) {
                workflowModelPreferenceRows(owner: owner, operation: node.operationID, quick: false,
                    selection: controller.modelSelection(for: node), language: languageStore,
                    isCurrent: {
                        !readOnly && owner.workflow === controller && controller.canEditCanvas &&
                            controller.allowsSelection(target) && (controller.selectedNodeIDs.isEmpty
                                ? controller.selectedNodeID == node.id : controller.selectedNodeIDs == [node.id])
                    }, report: { controller.reportIssue($0) })
            }
        } label: { Image(systemName: "ellipsis").frame(minWidth: WorkbenchDesign.Height.control, minHeight: WorkbenchDesign.Height.control) }
            .buttonStyle(WorkbenchChromeButtonStyle(shape: .circle))
            .accessibilityLabel(workflowText(languageStore, "container.more"))
            .accessibilityIdentifier("workflow-inspector-node-menu")
    }

    @ViewBuilder private func filterProperties(_ node: WorkflowNode, model: WorkflowInspectorModel) -> some View {
        if let projection = filterInspector, projection.nodeID == node.id,
           projection.graphID == controller.graph?.id, projection.projectID == controller.projectID,
           projection.instanceID == controller.projectInstanceID {
            WorkflowInspectorSection(workspaceText(languageStore, "commonSettings")) {
                WorkflowAssetContainerView(controller: controller, node: node, presentation: projection.presentation)
                    .filterSettings.id(ObjectIdentifier(projection.presentation))
            }
        }
        if controller.registry.definition(for: node, tools: controller.tools)?.fields.isEmpty == false {
            parameters(node, model: model)
        }
        if let definition = controller.registry.definition(for: node, tools: controller.tools) {
            WorkflowInspectorSection(workflowText(languageStore, "workflow.section.ports")) {
                ForEach(definition.inputs) { port in filterPort(port, node: node, input: true) }
                ForEach(definition.outputs) { port in filterPort(port, node: node, input: false) }
            }
        }
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
            DisclosureGroup(workflowText(languageStore, "workflow.section.execution")) {
                execution(node)
                history(node)
            }
            DisclosureGroup(workflowText(languageStore, "childPanel.name.metadata")) {
                identity(node, model: model)
                WorkflowRegistrationView(node: node, controller: controller)
            }
        }.padding(.horizontal, WorkbenchDesign.Space.labelInset)
    }

    @ViewBuilder private func filterPort(_ port: WorkflowPortDefinition, node: WorkflowNode, input: Bool) -> some View {
        let portName = WorkflowCanvasPresentation.portTitle(operationID: node.operationID, port: port, input: input, language: languageStore)
        let description = WorkflowCanvasPresentation.portDetail(port, language: languageStore)
        let connections = controller.graph?.connections.filter {
            input ? ($0.targetNode == node.id && $0.targetPort == port.id) : ($0.sourceNode == node.id && $0.sourcePort == port.id)
        } ?? []
        if connections.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.textBaselineGap) {
                Text(portName)
                Text(workflowText(languageStore, "workflow.port.notConnected"))
                    .font(.system(size: WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail)
            }.font(.system(size: WorkbenchDesign.Font.body)).help(description)
        } else {
            ForEach(connections) { connection in
                HStack(spacing: WorkbenchDesign.Space.iconLabelGap) {
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.textBaselineGap) {
                        Text(portName).font(.system(size: WorkbenchDesign.Font.body)).help(description)
                        let source = WorkflowConnectionPresentation.title(connection, graph: controller.graph, registry: controller.registry,
                                                                          tools: controller.tools, language: languageStore)
                        if input {
                            DisclosureGroup {
                                WorkflowConnectionInspection(controller: controller, connection: connection)
                            } label: { Text(source) }
                            .font(.system(size: WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail)
                        } else {
                            Text(source).font(.system(size: WorkbenchDesign.Font.caption)).foregroundStyle(.workbenchDetail)
                        }
                    }
                    Spacer(minLength: 0)
                    let disconnectLabel = workflowText(languageStore, "workflow.action.disconnect")
                    WorkbenchMenu(disconnectLabel) {
                        WorkbenchMenuAction(disconnectLabel) {
                            guard controller.canEditCanvas, !readOnly, controller.graph?.connections.contains(connection) == true else { return }
                            controller.disconnect(connection.id)
                        }
                    }.disabled(readOnly || !controller.canEditCanvas)
                }
            }
        }
    }

    private func identity(_ node: WorkflowNode, model: WorkflowInspectorModel, internalModels: WorkflowToolModelInspector.Content? = nil) -> some View {
        WorkflowInspectorSection(workflowText(languageStore, "workflow.section.node")) {
            let resolved = WorkflowNodeIdentity.resolve(node: model.headingNode,
                definition: controller.registry.definition(for: node, tools: controller.tools),
                modelChoices: controller.modelChoices, assets: controller.availableAssets,
                tools: controller.tools, language: languageStore)
            if internalModels == nil, let definition = controller.registry.definition(for: node, tools: controller.tools) {
                let target = definition.modelKind == nil ? nil : controller.modelSelectionTarget(nodeID: node.id)
                let status = model.selection?.blockerCode.map { workflowText(languageStore, $0) }
                    ?? workbenchModelReadinessText(modelReadiness[model.identity ?? ""] ?? .unknown, language: languageStore)
                WorkbenchModelCard(definition: definition, modelID: model.identity,
                    choices: controller.modelChoices, status: status,
                    change: target.flatMap { modelPicker(for: $0) },
                    canChange: !readOnly && controller.canEditCanvas,
                    changeUnavailableReason: canvasHelpReason(controller, readOnly: readOnly, language: languageStore),
                    usingDefault: model.automatic)
                if let target, let selection = model.selection, selection.isAutomatic {
                    WorkbenchActionRow(workflowText(languageStore, "modelManagement.selectResource"), icon: "pin", opens: false) {
                        guard !readOnly else { return }
                        pinAutomaticModel(selection, to: target)
                    }
                    .disabled(readOnly || !controller.canEditCanvas)
                    .accessibilityIdentifier("workflow-model-pin-automatic")
                } else if let target, target.canFollowDefault, controller.allowsSelection(target) {
                    WorkbenchActionRow(workflowText(languageStore, "workflow.model.followDefault"), icon: "arrow.uturn.backward", opens: false) {
                        guard !readOnly else { return }
                        controller.followDefault(target)
                    }
                    .disabled(readOnly || !controller.canEditCanvas)
                    .accessibilityIdentifier("workflow-model-follow-default")
                }
            }
            if let annotation = resolved.annotation, annotation != resolved.title {
                Text(annotation).font(.callout).foregroundStyle(.workbenchDetail)
            }
            Button { showTechnical.toggle() } label: {
                HStack {
                    Text(CommonText.technicalInformation.text(languageStore))
                    Spacer()
                    Image(systemName: showTechnical ? "chevron.down" : "chevron.right")
                }
            }
            .buttonStyle(WorkbenchRowButtonStyle())
            .accessibilityIdentifier("canvas-technical-toggle")
            if showTechnical {
                if let identity = model.identity {
                    WorkflowModelPreparationView(identity: identity,
                        fallbackReady: model.selection?.blocker == nil && modelReadiness[identity] == .available)
                }
                WorkflowTechnicalDetails(value: node.id.uuidString + "\n" + node.operationID + "\n" + String(node.definitionVersion) + "\n" + String(describing: node.parameters) + "\n" + String(describing: node.assetReference) + "\n" + String(describing: node.control))
                WorkflowMetadataRow(workflowText(languageStore, "workflow.metadata.operation"),
                                    node.operationID)
                WorkflowMetadataRow(workflowText(languageStore, "workflow.metadata.definitionVersion"),
                                    String(node.definitionVersion))
            }
            if controller.registry.operation(node.operationID)?.definition.interaction == .assetInput {
                WorkbenchMenu(workflowText(languageStore, "workflow.asset.referenceExisting")) {
                    WorkbenchMenuForEach(controller.availableAssets) { asset in
                        WorkbenchMenuAction(asset.name + " · " + asset.mediaType) {
                            Task { await controller.bindExistingAsset(asset.id, nodeID: node.id) }
                        }
                    }
                }.disabled(readOnly || !controller.canEditCanvas || controller.availableAssets.isEmpty)
                Button(workflowText(languageStore, "workflow.asset.chooseImport"),
                       systemImage: "square.and.arrow.down") { onImport(node.id) }
                    .disabled(readOnly || !controller.canEditCanvas)
                    .accessibilityIdentifier("workflow-import-\(node.id.uuidString)")
                Button(workflowText(languageStore, "workflow.asset.record", fallback: "录制原声"), systemImage: "mic") { onRecord(node.id) }
                    .disabled(readOnly || controller.isRunning)
                    .accessibilityIdentifier("workflow-record-\(node.id.uuidString)")
            }
            if let asset = node.assetReference {
                WorkflowAssetIdentity(reference: asset)
            }
        }
    }

    @ViewBuilder
    private func parameters(_ node: WorkflowNode, model: WorkflowInspectorModel) -> some View {
        WorkflowInspectorSection(workflowText(languageStore, "workspace.commonSettings")) {
            if let definition = controller.registry.definition(for: node, tools: controller.tools) {
                if definition.fields.isEmpty {
                    Text(workflowText(languageStore, "workflow.parameters.none"))
                        .foregroundStyle(.workbenchDetail)
                }
                let hasReferences = controller.graph?.connections.contains {
                    $0.targetNode == node.id && $0.targetPort == "ref"
                } == true
                if WorkflowModelRoutes.needsThinkingReset(node, selection: model.identity), let graphID = controller.graph?.id {
                    Button(workflowText(languageStore, "workflow.thinking.resetUnsupported")) {
                        guard controller.graph?.id == graphID, controller.graph?.nodes.contains(node) == true else { return }
                        controller.setParameter(nodeID: node.id, key: "thinking", value: .text("off"))
                    }.disabled(readOnly || !controller.canEditCanvas)
                }
                let visible = definition.fields.filter {
                    WorkflowParameterPresentation.isVisible($0, node: node, hasReferenceImages: hasReferences, selection: model.identity)
                }
                ForEach(visible.filter { !WorkflowParameterPresentation.advanced.contains($0.id) }) { field in
                    fieldEditor(field, node: node, definition: definition, model: model)
                }
                let advanced = visible.filter { WorkflowParameterPresentation.advanced.contains($0.id) }
                if !advanced.isEmpty {
                    DisclosureGroup(workflowText(languageStore, "workspace.advanced")) {
                        ForEach(advanced) { field in fieldEditor(field, node: node, definition: definition, model: model) }
                        if let graphID = controller.graph?.id {
                            QwenSamplingControls(node: node, owner: node.id.uuidString, focus: samplingFocus) { row, _ in
                                guard !readOnly, controller.canEditCanvas, controller.graph?.id == graphID,
                                      controller.graph?.nodes.first(where: { $0.id == node.id }) == node else { return }
                                var edited = node
                                edited.parameters.merge(row) { _, recommended in recommended }
                                if edited != node {
                                    controller.updateNode(edited, in: graphID)
                                    samplingFocus.replacedSamplingValues()
                                }
                            }.disabled(readOnly || !controller.canEditCanvas)
                        }
                    }.workbenchHelp("MODEL-ADVANCED")
                }
            } else {
                Text(workflowText(
                    languageStore,
                    "workflow.parameters.unknown",
                    fallback: "未知操作或定义版本，参数保持原样且不可编辑。"
                ))
                    .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private func fieldEditor(_ field: WorkflowFieldDefinition, node: WorkflowNode,
                                          definition: WorkflowOperationDefinition, model: WorkflowInspectorModel) -> some View {
        if CreativeControl.role(for: node, field: field.id) != nil {
            CreativeFieldEditor(node: node, field: field, controller: controller, readOnly: readOnly)
                .accessibilityIdentifier("workflow-field-" + field.id)
        } else {
            WorkflowFieldEditor(field: field, operationID: node.operationID, nodeID: node.id, pendingTextFocus: $pendingTextFocus,
                timingText: WorkflowVideoRecipe.isTimingField(field.id, operationID: node.operationID)
                    ? $videoFieldText[field.id] : nil,
                modelIdentity: model.identity,
                value: WorkflowParameterPresentation.value(field, node: node),
                readOnly: readOnly || !controller.canEditCanvas,
                modelName: field.id == "modelID" ? model.fieldName(definition: definition,
                    choices: controller.modelChoices, language: languageStore) : nil,
                onChange: samplingFocus.guardingNumericEdit(field.id) {
                    controller.setParameter(nodeID: node.id, key: field.id, value: $0)
                })
                .id(node.id)
                .qwenSamplingField(field, operationID: node.operationID, owner: node.id.uuidString, focus: samplingFocus)
            QwenBudgetDescription(node: node, field: field)
        }
        // The graph can reject an intermediate integer (e.g. a partial H3 frame count).
        if field.id == "frameCount", videoFieldText.allSatisfy({ Int($0.value) == node.parameters[$0.key]?.integer }) {
            VideoDurationDescription(node: node, raw: videoFieldText)
        }
    }

    @ViewBuilder
    private func ports(_ node: WorkflowNode) -> some View {
        WorkflowInspectorSection(workflowText(languageStore, "workflow.section.ports")) {
            if let definition = controller.registry.definition(for: node, tools: controller.tools) {
                Text(workflowText(languageStore, "workflow.port.inputs"))
                    .font(.system(size: WorkbenchDesign.Font.caption, weight: .semibold))
                if definition.inputs.isEmpty {
                    Text(workflowText(languageStore, "workflow.port.noInputs"))
                        .foregroundStyle(.workbenchDetail)
                }
                ForEach(definition.inputs) { port in
                    let incoming = controller.graph?.connections.filter {
                        $0.targetNode == node.id && $0.targetPort == port.id
                    } ?? []
                    VStack(alignment: .leading, spacing: WorkbenchDesign.Space.segmentGap) {
                        Text(WorkflowCanvasPresentation.portTitle(
                            operationID: node.operationID, port: port, input: true, language: languageStore
                        )).font(.system(size: WorkbenchDesign.Font.body))
                        Text(WorkflowCanvasPresentation.portSummary(port, language: languageStore))
                            .help(WorkflowCanvasPresentation.portDetail(port, language: languageStore))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        if incoming.isEmpty {
                            Text(port.required
                                 ? workflowText(languageStore, "workflow.port.notConnected")
                                 : workflowText(languageStore, "workflow.port.notProvided"))
                                .workbenchSheetFont(WorkbenchDesign.Font.caption)
                                .foregroundStyle(port.required ? Color.orange : Color.secondary)
                        }
                        ForEach(incoming) { connection in
                            HStack {
                                let title = WorkflowConnectionPresentation.title(connection, graph: controller.graph, registry: controller.registry, tools: controller.tools, language: languageStore)
                                Text(title).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().lineLimit(1).help(title)
                                Spacer()
                                Button(workflowText(languageStore, "workflow.action.disconnect"),
                                       systemImage: "link.badge.minus") {
                                    controller.disconnect(connection.id)
                                }
                                .font(.system(size: WorkbenchDesign.Font.caption))
                                .disabled(readOnly)
                            }
                            WorkflowConnectionInspection(controller: controller, connection: connection)
                        }
                    }
                    .padding(.vertical, WorkbenchDesign.Space.compactInset)
                }
                Text(workflowText(languageStore, "workflow.port.outputs"))
                    .font(.system(size: WorkbenchDesign.Font.caption, weight: .semibold)).padding(.top, WorkbenchDesign.Space.compactInset)
                if definition.outputs.isEmpty {
                    Text(workflowText(languageStore, "workflow.port.noOutputs"))
                        .foregroundStyle(.workbenchDetail)
                }
                ForEach(definition.outputs) { port in
                    HStack {
                        Text(WorkflowCanvasPresentation.portTitle(
                            operationID: node.operationID, port: port, input: false, language: languageStore
                        ))
                        Spacer()
                        Text(WorkflowCanvasPresentation.portSummary(port, language: languageStore))
                            .help(WorkflowCanvasPresentation.portDetail(port, language: languageStore))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func execution(_ node: WorkflowNode) -> some View {
        WorkflowInspectorSection(workflowText(languageStore, "workflow.section.execution")) {

            if let step = exactResult ? resultRecord?.step : controller.presentationStep(nodeID: node.id, runID: resultRunID) {
                let comparison = resultRunID.map { controller.outputComparison(step, runID: $0) } ?? controller.presentationStatus(for: node.id)?.comparison ?? .matching
                HStack {
                    WorkflowStatusBadge(status: step.status, comparison: comparison)
                    Spacer()
                    Text(step.node.title).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                }
                if case .unavailable(let diagnostic) = comparison { WorkflowTechnicalDetails(value: diagnostic) }
                if let error = step.error {
                    WorkbenchIssueText(raw: error, key: step.errorCode, arguments: step.errorArguments ?? [:])
                        .foregroundStyle(.red)
                }
                if step.status == .waiting {
                    if let task = step.humanTask {
                        WorkflowHumanTaskForm(task: task, onSaveDraft: { controller.editHumanDraft(stepID: step.id, value: $0) },
                            onSubmit: { value in Task { await controller.decideHuman(stepID: step.id, value: value, expectedTask: task) } },
                            onReject: { Task { await controller.decideHuman(stepID: step.id, value: nil, reject: true, expectedTask: task) } }).id(step.id).disabled(readOnly)
                    } else {
                        WorkflowWaitingDecision(controller: controller, step: step, readOnly: readOnly, preview: controller.preview).id(step.id)
                    }
                }
                if step.status != .waiting {
                WorkflowStepValues(title: workflowText(languageStore, "workflow.port.outputs"),
                                   values: step.outputs, portOwner: step.node, portsAreInputs: false,
                                   controller: controller, onReturnText: onReturnText,
                                   allowsReturn: !readOnly, metadata: metadata,
                                   resultScope: resultRunID.flatMap { run in controller.projectID.map { project in
                                       .init(mode: .run, projectID: project, instanceID: controller.projectInstanceID, runID: run, nodeID: step.node.id, stepID: step.id)
                                   } }, scopeDescription: controller.runs.first(where: { $0.id == resultRunID }).map { run in
                                       WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: languageStore) + " · " + step.node.title + " · " + (resultRecord.map { WorkflowHumanPresentation.call($0, in: WorkflowWorkspacePanels.records(in: run), language: languageStore) } ?? "")
                                   })
                }
                WorkflowTechnicalDetails(value: "Run: " + (resultRunID?.uuidString ?? "—") + "\nCall: " + step.id.uuidString + "\nNode: " + step.node.id.uuidString + "\n" + String(describing: resultRecord?.address))
                if step.status == .partial {
                    Button(workflowText(languageStore, "workflow.action.retryFailedCandidates"),
                           systemImage: "arrow.clockwise") {
                        Task { await controller.retryFailedCandidates(stepID: step.id) }
                    }
                    .disabled(readOnly)
                }
                DisclosureGroup(workflowText(languageStore, "workspace.recordedDetails")) {
                WorkflowStepValues(
                                   title: workflowText(languageStore, "workflow.execution.inputSnapshot"),
                                   values: step.inputs, portOwner: step.node, portsAreInputs: true,
                                   controller: controller, onReturnText: onReturnText,
                                   allowsReturn: false, metadata: metadata)
                    Text(String(describing: step.node.parameters)).workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                }
            } else {
                Text(workflowText(languageStore, "workflow.execution.noRuns"))
                    .foregroundStyle(.workbenchDetail)
            }
        }
    }

    @ViewBuilder
    private func history(_ node: WorkflowNode) -> some View {
        WorkflowInspectorSection(workflowText(languageStore, "workflow.section.history")) {
            let related = controller.history(for: node.id).filter { resultRunID == nil || $0.id == resultRunID }
            if related.isEmpty {
                Text(workflowText(languageStore, "workflow.history.none"))
                    .foregroundStyle(.workbenchDetail)
            }
            ForEach(related.reversed()) { run in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(run.createdAt, format: .dateTime.month().day().hour().minute())
                        Spacer()
                        Text(WorkflowReviewStatus.title(run, language: languageStore))
                            .foregroundStyle(.workbenchDetail)
                    }
                    WorkflowTechnicalDetails(value: run.id.uuidString)
                    ForEach(WorkflowWorkspacePanels.records(in: run)) { call in
                        DisclosureGroup(call.step.node.title + " · " + WorkflowCanvasPresentation.statusTitle(call.step.status, language: languageStore)) {
                            if let revealLibrary {
                                Button(CommonText.showInProjectAssetLibrary.text(languageStore)) {
                                    revealLibrary(.init(controller: controller, source: .call(.init(address: call.address, stepID: call.id)), name: WorkflowHumanPresentation.run(run, in: controller.runs, stages: controller.batchStages, language: languageStore) + " · " + WorkflowHumanPresentation.call(call, in: WorkflowWorkspacePanels.records(in: run), language: languageStore)))
                                }
                            }
                            WorkflowTechnicalDetails(value: String(describing: call.address) + "\n" + call.id.uuidString)
                            if controller.canRerunCall(call) {
                                Button(workflowText(languageStore, "workflow.scope.rerunCall")) {
                                    pendingCall = .init(address: call.address, stepID: call.step.id)
                                }.disabled(readOnly)
                            }
                            WorkflowStepValues(title: workflowText(languageStore, "workflow.port.outputs"), values: call.step.outputs, portOwner: call.step.node, portsAreInputs: false, controller: controller, onReturnText: onReturnText, allowsReturn: !readOnly, metadata: metadata)
                            if call.step.id != controller.presentationStep(nodeID: node.id, runID: resultRunID)?.id, call.step.status == .waiting {
                                if let task = call.step.humanTask {
                                    WorkflowHumanTaskForm(task: task, onSaveDraft: { controller.editHumanDraft(stepID: call.id, value: $0) },
                                        onSubmit: { value in Task { await controller.decideHuman(stepID: call.id, value: value, expectedTask: task) } },
                                        onReject: { Task { await controller.decideHuman(stepID: call.id, value: nil, reject: true, expectedTask: task) } }).id(call.id).disabled(readOnly)
                                } else {
                                    WorkflowWaitingDecision(controller: controller, step: call.step, readOnly: readOnly, preview: controller.preview).id(call.id)
                                }
                            }
                        }
                    }
                    if WorkflowCanvasPresentation.canResume(run.status) {
                        WorkflowRunRecoveryButton(controller: controller, run: run, readOnly: readOnly)
                    }
                }
                .padding(8)
                .foregroundStyle(.workbenchPrimary)
                .background(.workbenchBlock, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func pinAutomaticModel(_ selection: WorkflowModelResolution, to target: WorkflowModelSelectionTarget) {
        let owner = viewerModel?.projectSession
        Task { @MainActor in
            do {
                try owner?.checkWorkflowModelSelection(target: target, controller: controller)
                let identity = try controller.validateAutomaticModel(selection, for: target)
                if let installation = selection.installation {
                    // Use the same exact-copy validation and bookmark as the library chooser.
                    guard let owner else {
                        throw DIssue(workflowText(languageStore, "state.failure.modelLibraryUnavailable"),
                                            code: "state.failure.modelLibraryUnavailable")
                    }
                    _ = try await owner.selectWorkflowInstallation(id: installation) { choice in
                        try owner.checkWorkflowModelSelection(target: target, controller: controller)
                        let current = try controller.validateAutomaticModel(selection, for: target)
                        guard choice.id == current, choice.kind == target.kind else {
                            throw DIssue(workflowText(languageStore, "workflow.issue.modelIdentityMismatch"),
                                                code: "workflow.issue.modelIdentityMismatch")
                        }
                    }
                    try owner.checkWorkflowModelSelection(target: target, controller: controller)
                }
                controller.bindModel(identity, to: target)
            } catch {
                controller.reportIssue(.init(presenting: error, fallbackCode: "workflow.stepStatus.failed"))
            }
        }
    }

    private func modelPicker(for target: WorkflowModelSelectionTarget) -> (() -> Void)? {
        guard target.canChangeModel, controller.allowsSelection(target) else { return nil }
        return {
            guard !readOnly, controller.allowsSelection(target) else { return }
            switch target.kind {
            case .image: onImageModel()
            case .text: onTextModel()
            case .music, .video, .pitch: onAdditionalModel(target.kind)
            }
        }
    }
}

/// Inspecting a fixed tool is read-only. A separate explicit action may open an editable copy.
private struct WorkflowFixedToolSheet: View {
    let controller: WorkflowController
    let reference: WorkflowToolReference
    let onCopy: () -> Void
    @Environment(\.dLanguageStore) private var language

    private var tool: WorkflowToolDefinition? {
        WorkflowNodeIdentity.fixedTool(reference: reference, tools: controller.tools)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            WorkbenchScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    Text(workflowText(language, "common.format.version", arguments: ["version": String(reference.version)])).workbenchSheetFont(WorkbenchDesign.Font.caption)
                    if let tool {
                        Text(tool.name).font(.headline)
                        WorkflowInspectorSection(workflowText(language, "canvas.tool.interface", fallback: "公开端口")) {
                            if let interface = tool.graph.interface {
                                Text(workflowText(language, "workflow.port.inputs"))
                                    .font(.subheadline.weight(.semibold))
                                ForEach(interface.inputs) { input in
                                    Text((tool.registration?.inputLabels[input.name] ?? input.name) + " · " + WorkflowDatumSnapshotText.schema(input.type, language: language)
                                        + " · " + workflowText(language, input.required ? "workflow.port.required" : "workflow.port.optional"))
                                        .font(.callout)
                                }
                                Text(workflowText(language, "workflow.port.outputs"))
                                    .font(.subheadline.weight(.semibold))
                                ForEach(interface.outputs) { output in
                                    Text((tool.registration?.outputLabels[output.name] ?? output.name) + " · " + WorkflowDatumSnapshotText.schema(output.schema, language: language)).font(.callout)
                                }
                            } else {
                                Text(workflowText(language, "canvas.tool.noInterface", fallback: "未声明公开端口"))
                                    .foregroundStyle(.workbenchDetail)
                            }
                        }
                        WorkflowInspectorSection(workflowText(language, "canvas.tool.nodes", fallback: "内部节点")) {
                            ForEach(tool.graph.nodes) { node in
                                let definition = controller.registry.definition(for: node, tools: controller.tools)
                                let identity = WorkflowNodeIdentity.resolve(node: node, definition: definition,
                                    modelChoices: controller.modelChoices, assets: controller.availableAssets,
                                    tools: controller.tools, language: language)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(identity.title).font(.callout.weight(.medium))
                                    Text(identity.detail ?? "").workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                    if let definition {
                                        Text(definition.inputs.map { WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: $0, input: true, language: language) }.joined(separator: ", ") + " → "
                                            + definition.outputs.map { WorkflowCanvasPresentation.portTitle(operationID: definition.id, port: $0, input: false, language: language) }.joined(separator: ", "))
                                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                                    }
                                }
                            }
                        }
                        WorkflowInspectorSection(workflowText(language, "canvas.tool.connections", fallback: "内部连接")) {
                            if tool.graph.connections.isEmpty {
                                Text(workflowText(language, "canvas.tool.noConnections", fallback: "没有内部连接"))
                                    .foregroundStyle(.workbenchDetail)
                            }
                            ForEach(tool.graph.connections) { connection in
                                Text(WorkflowConnectionPresentation.title(connection, graph: tool.graph, registry: controller.registry, tools: controller.tools, language: language))
                                    .workbenchSheetFont(WorkbenchDesign.Font.caption).monospaced().textSelection(.enabled)
                            }
                        }
                        WorkflowTechnicalDetails(value: reference.id.uuidString + "\n" + reference.digest + "\n" + WorkflowToolModelInspector.technicalInformation(tool))
                    } else {
                        WorkflowTechnicalDetails(value: reference.id.uuidString + "\n" + reference.digest)
                        Label(workflowText(language, "canvas.tool.unavailable", fallback: "固定工具的版本或摘要不匹配，无法查看或复制。"),
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if tool != nil {
                HStack {
                    Spacer()
                    Button(workflowText(language, "canvas.tool.copy"), action: onCopy)
                        .buttonStyle(WorkbenchPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                        .help(workflowText(language, "workflow.language.tools.copyHelp"))
                        .disabled(!controller.canEditCanvas)
                }
            }
        }
        .workbenchSheetTextPadding()
        .accessibilityIdentifier("canvas-fixed-tool-sheet")
    }
}
